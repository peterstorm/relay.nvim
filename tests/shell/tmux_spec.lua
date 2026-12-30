-- Integration: a private tmux server, with `cat` standing in for Claude.
local tmux_adapter = require("relay.shell.tmux")

describe("tmux.says_missing", function()
  it("recognises a missing server or pane in any tmux's wording", function()
    truthy(tmux_adapter.says_missing("no server running on /tmp/tmux-1000/default"))
    truthy(tmux_adapter.says_missing("error connecting to /run/user/1000/tmux-1000/x (No such file or directory)"))
    truthy(tmux_adapter.says_missing("can't find pane: %999"))
  end)
  it("does not take other failures for a missing pane", function()
    truthy(not tmux_adapter.says_missing("open terminal failed: not a terminal"))
    truthy(not tmux_adapter.says_missing(""))
    truthy(not tmux_adapter.says_missing(nil))
  end)
end)

if vim.fn.executable("tmux") ~= 1 then
  io.stdout:write("skip tmux integration: no tmux\n")
  return
end

local server = "relay-test-" .. vim.uv.os_getpid()
local TMUX = { "tmux", "-L", server, "-f", "/dev/null" }

local function tmux(args)
  return vim.system(vim.list_extend(vim.list_extend({}, TMUX), args), { text = true }):wait()
end

---Start a pane running `cat > out` and return its pane id and output path. With `brackets`
---the pane asks for bracketed pastes first, as Claude does.
---@param brackets boolean?
local function cat_pane(brackets)
  local out = vim.fn.tempname()
  local ask = brackets and "printf '\\033[?2004h'; " or ""
  local done = tmux({ "new-session", "-d", "-P", "-F", "#{pane_id}", "-x", "120", "-y", "30", ask .. "exec cat > " .. out })
  assert(done.code == 0, done.stderr)
  local pane = vim.trim(done.stdout)
  await(function()
    return vim.trim(tmux({ "display-message", "-p", "-t", pane, "#{pane_current_command}" }).stdout) == "cat"
  end, 2000, "the pane to run cat")
  return pane, out
end

local function target_of(pane)
  return { transport = "tmux", agent = "claude", pane = pane, window = "@0", cwd = "/", label = "test pane" }
end

local function config(over)
  return vim.tbl_extend("force", { tmux = TMUX, claude_commands = { "cat" }, submit_delay_ms = 50 }, over or {})
end

---Start a delivery; returns a function that waits for its result.
local function start(pane, text, delivery, over)
  local got
  tmux_adapter.deliver(target_of(pane), { delivery = delivery }, text, config(over), function(r)
    got = r
  end)
  return function()
    return await(function()
      return got
    end, 3000, "the delivery")
  end
end

local function deliver(pane, text, delivery, over)
  return start(pane, text, delivery, over)()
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

  -- The person scrolled up to read (copy mode), or left another tmux mode on the pane: keys go
  -- to the mode, and its screen has no bracketed paste.
  for _, mode in ipairs({ "copy-mode", "clock-mode" }) do
    describe("into a pane in " .. mode, function()
      local function pane_in_mode()
        local pane, out = cat_pane(true)
        eq(0, tmux({ mode, "-t", pane }).code)
        eq("1", vim.trim(tmux({ "display-message", "-p", "-t", pane, "#{pane_in_mode}" }).stdout))
        return pane, out
      end

      it("submits a message of several lines as one paste", function()
        local pane, out = pane_in_mode()
        eq({ ok = true }, deliver(pane, "one\ntwo", "submit"))
        eq("\27[200~one\ntwo\27[201~\n", read_eventually(out, "\27[200~one\ntwo\27[201~\n"))
      end)

      it("submits when the mode starts between the paste and its Enter", function()
        local pane, out = cat_pane(true)
        local wait = start(pane, "ask", "submit", { submit_delay_ms = 400 })
        await(function()
          return tmux({ "capture-pane", "-p", "-t", pane }).stdout:find("ask", 1, true)
        end, 2000, "the paste")
        eq(0, tmux({ mode, "-t", pane }).code)
        eq({ ok = true }, wait())
        eq("\27[200~ask\27[201~\n", read_eventually(out, "\27[200~ask\27[201~\n"))
      end)

      it("shows a draft", function()
        local pane, out = pane_in_mode()
        eq({ ok = true }, deliver(pane, "one\ntwo", "draft"))
        eq("\27[200~one\n", read_eventually(out, "\27[200~one\n"))
        eq("0", vim.trim(tmux({ "display-message", "-p", "-t", pane, "#{pane_in_mode}" }).stdout))
      end)
    end)
  end

  it("keeps overlapping deliveries apart", function()
    local pane, out = cat_pane()
    local waits = {}
    for i = 1, 4 do
      waits[i] = start(pane, ("message %d\n"):format(i), "draft")
    end
    for _, wait in ipairs(waits) do
      eq({ ok = true }, wait())
    end
    local lines
    vim.wait(3000, function()
      lines = vim.fn.filereadable(out) == 1 and vim.fn.readfile(out) or {}
      return #lines == 4
    end, 20)
    table.sort(lines)
    eq({ "message 1", "message 2", "message 3", "message 4" }, lines)
  end)

  it("refuses a pane that no longer runs the agent", function()
    local pane = cat_pane()
    eq({ ok = false, error = { kind = "target_gone", label = "test pane" } }, deliver(pane, "x", "draft", { claude_commands = { "claude" } }))
  end)

  it("refuses a pane that does not exist", function()
    eq("target_gone", deliver("%999", "x", "draft").error.kind)
  end)

  it("refuses a pane whose server is gone", function()
    eq("target_gone", deliver("%1", "x", "draft", { tmux = { "tmux", "-L", server .. "-never", "-f", "/dev/null" } }).error.kind)
  end)

  it("reports any other tmux failure as a failure, not a departure", function()
    local broken = { "sh", "-c", "echo 'open terminal failed: not a terminal' >&2; exit 1", "--" }
    local r = deliver("%1", "x", "draft", { tmux = broken })
    eq("transport_failed", r.error.kind)
    truthy(r.error.message:find("not a terminal", 1, true), r.error.message)
  end)

  tmux({ "kill-server" })
end)
