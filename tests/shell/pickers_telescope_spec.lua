-- The Telescope pickers, driven through their prompt buffer. Skipped without Telescope
-- (tests/deps/ or $RELAY_TEST_RTP provides telescope.nvim and plenary.nvim).
local backend = require("relay.shell.pickers_telescope")

if not backend.available() then
  -- CI installs the deps and sets this, so a broken install fails instead of skipping.
  assert(not vim.env.RELAY_REQUIRE_TELESCOPE, "RELAY_REQUIRE_TELESCOPE is set but telescope.nvim did not load")
  io.stdout:write("skip telescope pickers: telescope.nvim not on the runtimepath\n")
  return
end

local actions = require("telescope.actions")
local action_state = require("telescope.actions.state")

local CONFIG = { tmux = { "tmux", "-L", "relay-none-" .. vim.uv.os_getpid() } }
local P = backend.new(CONFIG, function(at)
  return "t" .. at
end)

---The prompt buffer of the open picker, once Telescope has drawn it.
local function prompt()
  return await(function()
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "TelescopePrompt" then
        return buf
      end
    end
  end, 3000, "the Telescope prompt")
end

---Type into the prompt and wait until the results settle on `count` entries.
local function type_and_wait(buf, text, count)
  local picker = action_state.get_current_picker(buf)
  picker:set_prompt(text)
  await(function()
    return picker.manager and picker.manager:num_results() == count
  end, 3000, ("%d results for %q"):format(count, text))
end

---Run open(cb) where cb collects every answer (nil included: `n` counts the calls), drive the
---picker, and return what was collected.
local function answers(open, drive)
  local got = { n = 0 }
  open(function(a)
    got.n = got.n + 1
    got[got.n] = a
  end)
  local buf = prompt()
  drive(buf)
  vim.wait(100, function()
    return false
  end)
  return got
end

local function closed()
  return #vim.tbl_filter(function(b)
    return vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "TelescopePrompt"
  end, vim.api.nvim_list_bufs()) == 0
end

---Telescope enters Insert mode by feeding keys; headless, nothing types them, so drop them
---(and any open picker) before the next spec runs.
local function settle()
  vim.wait(50, function()
    return false
  end)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "TelescopePrompt" then
      pcall(actions.close, b)
    end
  end
  while vim.fn.getchar(1) ~= 0 do
    vim.fn.getchar()
  end
  vim.cmd("stopinsert")
end

describe("telescope pickers", function()
  local it = function(name, fn)
    _G.it(name, function()
      local ok, e = pcall(fn)
      settle()
      assert(ok, e)
    end)
  end
  local targets = {
    { transport = "pi-socket", agent = "pi", socket = "/s1", pid = 1, cwd = "/p", label = "pi · one" },
    { transport = "pi-socket", agent = "pi", socket = "/s2", pid = 2, cwd = "/p", label = "pi · two" },
  }
  local no_reply = {
    last_reply = function()
      return nil
    end,
  }

  it("picks a target with <CR>, answering once", function()
    local got = answers(function(cb)
      P.pick_target(targets, "Send to", cb, no_reply)
    end, function(buf)
      type_and_wait(buf, "two", 1)
      actions.select_default(buf)
    end)
    eq(1, got.n)
    eq("/s2", got[1].socket)
    truthy(closed())
  end)

  it("answers nil, once, when dismissed", function()
    local got = answers(function(cb)
      P.pick_target(targets, "Send to", cb, no_reply)
    end, function(buf)
      actions.close(buf)
    end)
    eq({ n = 1 }, got)
  end)

  it("previews a target with its last reply", function()
    vim.o.columns = 200 -- Telescope hides the preview below 120 columns
    local seen
    P.pick_target(targets, "Send to", function() end, {
      last_reply = function(t)
        seen = t.socket
        return { name = "n", agent = "pi", at = 5, cwd = "/p", text = "last words", aborted = false, truncated = false }
      end,
    })
    local buf = prompt()
    local picker = action_state.get_current_picker(buf)
    local preview = await(function()
      local pb = picker.previewer and picker.previewer.state and picker.previewer.state.bufnr
      return pb and vim.api.nvim_buf_is_valid(pb) and table.concat(vim.api.nvim_buf_get_lines(pb, 0, -1, false), "\n"):find("last words", 1, true) and pb
    end, 3000, "the preview")
    truthy(preview)
    truthy(seen ~= nil)
    actions.close(buf)
  end)

  it("asks with a typed question that matches no preset", function()
    local got = answers(function(cb)
      P.ask_question({ "Explain this", "Quiz me on this" }, false, cb)
    end, function(buf)
      type_and_wait(buf, "why is it slow", 0)
      actions.select_default(buf)
    end)
    eq({ n = 1, { kind = "question", text = "why is it slow" } }, got)
  end)

  it("asks with the preset the typing narrowed to", function()
    local got = answers(function(cb)
      P.ask_question({ "Explain this", "Quiz me on this" }, false, cb)
    end, function(buf)
      type_and_wait(buf, "quiz", 1)
      actions.select_default(buf)
    end)
    eq({ n = 1, { kind = "question", text = "Quiz me on this" } }, got)
  end)

  it("offers no question when the basket allows it, and dismisses cleanly", function()
    local none = answers(function(cb)
      P.ask_question({ "Explain this" }, true, cb)
    end, function(buf)
      type_and_wait(buf, "no question", 1)
      actions.select_default(buf)
    end)
    eq({ n = 1, { kind = "none" } }, none)
    local dismissed = answers(function(cb)
      P.ask_question({ "Explain this" }, false, cb)
    end, function(buf)
      actions.close(buf)
    end)
    eq({ n = 1, { kind = "dismissed" } }, dismissed)
  end)

  it("lets the basket drop, clear and send, closing first", function()
    local calls = {}
    local b = {
      items = {
        { kind = "text", origin = "scratch", lang = "lua", text = "local x = 1" },
        { kind = "text", origin = "scratch", lang = "lua", text = "local y = 2" },
      },
    }
    local act = {
      drop = function(i)
        calls[#calls + 1] = "drop " .. i
      end,
      clear = function()
        calls[#calls + 1] = "clear"
      end,
      flush = function()
        calls[#calls + 1] = "flush"
      end,
    }
    P.show_basket(b, act)
    local buf = prompt()
    type_and_wait(buf, "y = 2", 1)
    vim.api.nvim_feedkeys(vim.keycode("<C-d>"), "x", false)
    eq({ "drop 2" }, calls)
    truthy(closed())
    P.show_basket(b, act)
    prompt()
    vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "x", false)
    eq({ "drop 2", "flush" }, calls)
  end)

  it("opens a basket reference at its lines with <CR>", function()
    local file = vim.fn.tempname() .. ".lua"
    local lines = {}
    for i = 1, 40 do
      lines[i] = ("local x%d = %d"):format(i, i)
    end
    vim.fn.writefile(lines, file)
    local b = { items = { { kind = "ref", path = file, range = { first = 20, last = 22 } } } }
    P.show_basket(b, {})
    local buf = prompt()
    type_and_wait(buf, "", 1)
    actions.select_default(buf)
    local real = vim.uv.fs_realpath(file) -- macOS: the temporary directory is behind a symlink
    await(function()
      return vim.uv.fs_realpath(vim.api.nvim_buf_get_name(0)) == real
    end, 3000, "the file opened")
    eq(20, vim.api.nvim_win_get_cursor(0)[1])
    vim.cmd("bwipeout!")
    vim.fn.delete(file)
  end)

  it("says the basket is empty instead of opening nothing", function()
    P.show_basket({ items = {} }, {})
    truthy(closed())
  end)

  it("picks a reply from the history", function()
    local list = {
      { name = "b", agent = "claude", at = 2, cwd = "/p", prompt = "Review this", text = "two", aborted = false, truncated = false },
      { name = "a", agent = "pi", at = 1, cwd = "/p", text = "one", aborted = false, truncated = false },
    }
    local got = answers(function(cb)
      P.pick_reply(list, cb)
    end, function(buf)
      type_and_wait(buf, "review", 1)
      actions.select_default(buf)
    end)
    eq(1, got.n)
    eq("b", got[1].name)
  end)

  it("copies a reply with <C-y> and stays open", function()
    local list = { { name = "a", agent = "pi", at = 1, cwd = "/p", text = "copy me", aborted = false, truncated = false } }
    local got = answers(function(cb)
      P.pick_reply(list, cb)
    end, function(buf)
      type_and_wait(buf, "", 1)
      vim.api.nvim_feedkeys(vim.keycode("<C-y>"), "x", false)
      eq("copy me", vim.fn.getreg('"'))
      eq(false, closed(), "copying leaves the picker open")
      actions.close(buf)
    end)
    eq({ n = 1 }, got, "then dismissing answers nil, once")
  end)

  it("previews a Neovim terminal target with its screen", function()
    vim.o.columns = 200
    vim.cmd("tabnew")
    local chan = vim.fn.has("nvim-0.11") == 1 and vim.fn.jobstart({ "cat" }, { term = true }) or vim.fn.termopen({ "cat" })
    local term = vim.api.nvim_get_current_buf()
    vim.fn.chansend(chan, "on the screen\n")
    await(function()
      return table.concat(vim.api.nvim_buf_get_lines(term, 0, -1, false), "\n"):find("on the screen", 1, true)
    end, 3000, "the terminal echo")
    local target = { transport = "nvim-term", agent = "claude", bufnr = term, chan = chan, cwd = "/p", label = "claude · term" }
    P.pick_target({ target }, "Send to", function() end, no_reply)
    local buf = prompt()
    local picker = action_state.get_current_picker(buf)
    local text = await(function()
      local pb = picker.previewer and picker.previewer.state and picker.previewer.state.bufnr
      local t = pb and vim.api.nvim_buf_is_valid(pb) and table.concat(vim.api.nvim_buf_get_lines(pb, 0, -1, false), "\n")
      return t and t:find("on the screen", 1, true) and t
    end, 3000, "the screen in the preview")
    truthy(text:find("## screen", 1, true), text)
    truthy(text:find("**transport**: `nvim-term`", 1, true), text)
    actions.close(buf)
    vim.fn.jobstop(chan)
    vim.cmd("tabclose!")
  end)
end)
