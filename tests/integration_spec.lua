-- relay as a user has it: setup() with the real ports, a private registry, a reply file landing.
local relay = require("relay")
local health = require("relay.health")

local CONFIG = { keymaps = false, ui = { picker = "native" } }

---Run fn(root) with XDG_RUNTIME_DIR pointing at a fresh directory and relay set up there;
---afterwards replies are switched off again and the directory removed.
local function in_registry(fn)
  local saved = vim.env.XDG_RUNTIME_DIR
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  vim.env.XDG_RUNTIME_DIR = root
  local ok, e = pcall(function()
    relay.setup(CONFIG)
    fn(root)
  end)
  relay.setup(vim.tbl_extend("force", CONFIG, { replies = { enabled = false } }))
  vim.env.XDG_RUNTIME_DIR = saved
  vim.fn.delete(root, "rf")
  assert(ok, e)
end

---Write a reply file the way an agent does: a dot-named temporary, then a rename.
local function land(root, name, record)
  local tmp = root .. "/relay/replies/." .. name .. ".tmp"
  vim.fn.writefile({ vim.json.encode(record) }, tmp)
  assert(vim.uv.fs_rename(tmp, root .. "/relay/replies/" .. name))
end

local function shows(buf, text)
  return await(function()
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find(text, 1, true)
  end, 3000, ("%q in the buffer"):format(text))
end

---A terminal in the current window running a program that stays, and that program's name. The name is
---read once the program has written: `cat` can be a wrapper (NixOS) that first runs as something else.
---@return integer chan, string name
local function open_terminal()
  local file = vim.fn.tempname()
  vim.fn.writefile({ "running" }, file)
  local cmd = { "cat", file, "-" }
  local chan = vim.fn.has("nvim-0.11") == 1 and vim.fn.jobstart(cmd, { term = true }) or vim.fn.termopen(cmd)
  shows(vim.api.nvim_get_current_buf(), "running")
  return chan, vim.api.nvim_get_proc(vim.fn.jobpid(chan)).name
end

describe("relay.send", function()
  it("reads a caller's relative ref from Neovim's directory and names it for the agent's", function()
    local dir = assert(vim.uv.fs_realpath(vim.fn.tempname():match("^(.*)/")))
    vim.fn.mkdir(dir .. "/repo/web", "p")
    local back = vim.fn.getcwd()
    local terminal = require("relay.shell.nvim_term")
    local deliver, sent = terminal.deliver, nil
    terminal.deliver = function(_, _, text, _, cb)
      sent = text
      cb({ ok = true })
    end
    local ok, e = pcall(function()
      vim.cmd("tabnew")
      vim.cmd.cd(dir .. "/repo")
      local chan, name = open_terminal()
      relay.setup(vim.tbl_extend("force", CONFIG, { claude_commands = { name }, replies = { enabled = false } }))
      vim.t.relay_target = "term:" .. vim.api.nvim_get_current_buf()
      vim.cmd.cd(dir .. "/repo/web")
      relay.send({ { kind = "ref", path = "src/a.ts" } }, { delivery = "submit" })
      eq("web/src/a.ts", sent)
      vim.fn.jobstop(chan)
      vim.cmd("tabclose!")
    end)
    terminal.deliver = deliver
    vim.cmd.cd(back)
    relay.setup(vim.tbl_extend("force", CONFIG, { replies = { enabled = false } }))
    assert(ok, e)
  end)
end)

describe("relay.setup", function()
  it("says which options it cannot use, once, and works with their defaults", function()
    local notify, said = vim.notify, {}
    vim.notify = function(msg, level)
      said[#said + 1] = { msg, level }
    end
    local ok, e = pcall(relay.setup, { keymaps = false, timeout = 5, ui = { picker = "fzf" }, replies = { enabled = false } })
    vim.notify = notify
    assert(ok, e)
    eq({ { 'relay: setup: there is no option timeout; ui.picker is one of "auto", "telescope", "native" (the default is used)', vim.log.levels.WARN } }, said)
    eq({ false, "auto" }, { relay.config().keymaps, relay.config().ui.picker })
    relay.config().keymaps = true
    eq(false, relay.config().keymaps, "a copy")
  end)
end)

describe("relay.set_source", function()
  it("speaks for its plugin's buffer through every key and command, across a second setup", function()
    local terminal = require("relay.shell.nvim_term")
    local deliver, sent = terminal.deliver, {}
    terminal.deliver = function(_, p, text, _, cb)
      sent[#sent + 1] = { text = text, delivery = p.delivery }
      cb({ ok = true })
    end
    local seen = {}
    local ok, e = pcall(function()
      vim.cmd("tabnew")
      local chan, name = open_terminal()
      local term = vim.api.nvim_get_current_buf()
      vim.cmd("new")
      local buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two", "three" })
      relay.set_source("reviews", function(s)
        if s.buf ~= buf then
          return nil
        end
        seen[#seen + 1] = s.range or "all"
        return { kind = "text", origin = "#7:a.lua", lang = "", text = s.text, note = "PR #7" }
      end)
      local config = { keymaps = true, prefix = ",z", claude_commands = { name }, ui = { picker = "native" }, replies = { enabled = false } }
      relay.setup(config)
      relay.setup(config)
      vim.t.relay_target = "term:" .. term
      vim.cmd("2,3RelaySend")
      vim.cmd("2RelayAsk Why?")
      vim.api.nvim_feedkeys(",zs", "mx", false)
      vim.api.nvim_feedkeys("ggVj,zs", "mx", false)
      vim.cmd("1RelayAdd")
      vim.api.nvim_feedkeys("ggVj,zb", "mx", false)
      relay.flush("Both?")
      local function block(text)
        return "#7:a.lua\nPR #7\n```\n" .. text .. "\n```"
      end
      eq({
        { delivery = "draft", text = block("two\nthree") .. "\n" },
        { delivery = "submit", text = "Why?\n\n" .. block("two") },
        { delivery = "draft", text = block("one\ntwo\nthree") .. "\n" },
        { delivery = "draft", text = block("one\ntwo") .. "\n" },
        { delivery = "submit", text = "Both?\n\n1. " .. block("one") .. "\n\n2. " .. block("one\ntwo") },
      }, sent)
      eq({ { first = 2, last = 3 }, { first = 2, last = 2 }, "all", { first = 1, last = 2 }, { first = 1, last = 1 }, { first = 1, last = 2 } }, seen)

      relay.set_source("reviews", nil)
      vim.cmd("1RelaySend")
      truthy(sent[6].text:find("^%[No Name%]:1\n"), "without its source the buffer is relay's again")
      vim.fn.jobstop(chan)
      vim.cmd("tabclose!")
    end)
    relay.set_source("reviews", nil)
    terminal.deliver = deliver
    for _, mode in ipairs({ "n", "x" }) do
      for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
        if m.lhs:sub(1, 2) == ",z" then
          vim.keymap.del(mode, m.lhs)
        end
      end
    end
    relay.setup(vim.tbl_extend("force", CONFIG, { replies = { enabled = false } }))
    assert(ok, e)
  end)
end)

describe("relay.send with something that is no item", function()
  it("sends nothing and tells the caller once", function()
    local notify, said, done = vim.notify, {}, {}
    vim.notify = function(msg)
      said[#said + 1] = msg
    end
    local ok, e = pcall(relay.send, { { kind = "ref", path = "/a" }, { kind = "ref" } }, { delivery = "draft" }, function(r)
      done[#done + 1] = r.error.kind
    end)
    vim.notify = notify
    assert(ok, e)
    eq({ "bad_item" }, done)
    eq({ "relay: not an item relay can send: a ref's path is a file name" }, said)
  end)
end)

describe("relay replies end to end", function()
  it("shows a reply file in the open view of the tab pinned to its session", function()
    in_registry(function(root)
      vim.cmd("tabnew")
      vim.t.relay_target = "pi:" .. root .. "/relay/pi-77.sock"
      relay.toggle_replies()
      local buf = vim.api.nvim_get_current_buf()
      truthy(vim.api.nvim_buf_get_name(buf):match("^relay://replies/"), "the view has focus")
      truthy(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]:find("No replies yet", 1, true))

      land(root, "pi-77.1765190000000.a.json", { v = 1, agent = "pi", session = "pi-77", at = 1765190000000, cwd = "/p", socket = root .. "/relay/pi-77.sock", prompt = "Explain this", text = "It parses." })
      shows(buf, "It parses.")
      eq(1, #relay.replies())

      relay.setup(CONFIG)
      eq(1, #relay.replies(), "a second setup keeps the replies heard")
      vim.cmd("tabclose!")
    end)
  end)

  it("matches a Claude reply to the Neovim terminal it ran in", function()
    if vim.v.servername == "" then
      vim.fn.serverstart()
    end
    in_registry(function(root)
      vim.cmd("tabnew")
      local chan = vim.fn.has("nvim-0.11") == 1 and vim.fn.jobstart({ "cat" }, { term = true }) or vim.fn.termopen({ "cat" })
      local term = vim.api.nvim_get_current_buf()
      vim.t.relay_target = "term:" .. term
      relay.toggle_replies()
      local buf = vim.api.nvim_get_current_buf()

      local job = vim.b[term].terminal_job_pid
      local function claude(nonce, text, pids)
        land(root, ("claude-s.1765190000000.%s.json"):format(nonce), { v = 1, agent = "claude", session = "claude-s", at = 1765190000000, cwd = "/p", nvim = vim.v.servername, pids = pids, text = text })
      end
      claude("b", "from another process", { 1 })
      claude("a", "from the terminal", { 2 ^ 22 + 7, job })
      shows(buf, "from the terminal")
      eq(nil, table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("another process", 1, true))
      eq({ "claude-s.1765190000000.b.json" }, vim.tbl_map(function(r)
        return r.name
      end, relay.stray_replies()))

      vim.fn.jobstop(chan)
      vim.cmd("tabclose!")
    end)
  end)

  it("listens for nothing when replies are off", function()
    in_registry(function()
      relay.setup(vim.tbl_extend("force", CONFIG, { replies = { enabled = false } }))
      eq(nil, relay.replies_state())
    end)
  end)
end)

describe(":checkhealth relay", function()
  it("reports the pickers and the replies listener", function()
    in_registry(function(root)
      vim.cmd("checkhealth relay")
      local buf = vim.api.nvim_get_current_buf()
      local function text()
        return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      end
      await(function()
        return text():find("relay.nvim: replies", 1, true) -- 0.11+ fills the report asynchronously
      end, 5000, "the health report")
      local report = text()
      truthy(report:find("pickers: vim.ui.select", 1, true), report)
      truthy(report:find("listening as " .. root .. "/relay/nvim-", 1, true), report)
      truthy(report:find("watching for reply files", 1, true), report)
      vim.cmd("bwipeout!")
    end)
  end)

  describe("the Claude hook check", function()
    ---claude_hook_installed() with CLAUDE_CONFIG_DIR holding `settings` as settings.json
    ---(nil writes none).
    local function installed(settings)
      local saved = vim.env.CLAUDE_CONFIG_DIR
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, "p")
      if settings then
        vim.fn.writefile(vim.split(settings, "\n"), dir .. "/settings.json")
      end
      vim.env.CLAUDE_CONFIG_DIR = dir
      local ok, got = pcall(health.claude_hook_installed)
      vim.env.CLAUDE_CONFIG_DIR = saved
      vim.fn.delete(dir, "rf")
      assert(ok, got)
      return got
    end

    local function stop_hooks(...)
      return vim.json.encode({ hooks = { Stop = { { hooks = { ... } } } } })
    end

    it("finds the reply hook on Stop", function()
      eq(true, installed(stop_hooks({ type = "command", command = "bun ~/.claude/hooks/nvim-relay-reply.ts" })))
    end)

    it("finds relay's plugin, from any marketplace, when it is on", function()
      eq(true, installed(vim.json.encode({ enabledPlugins = { ["other@x"] = true, ["nvim-relay@relay-nvim"] = true } })))
      eq(false, installed(vim.json.encode({ enabledPlugins = { ["nvim-relay@relay-nvim"] = false, ["my-nvim-relay@x"] = true } })))
      eq(false, installed(vim.json.encode({ enabledPlugins = { "nvim-relay@relay-nvim" } })), "a list is not how plugins are turned on")
    end)

    it("says no when Stop runs other hooks, or none", function()
      eq(false, installed(stop_hooks({ type = "command", command = "notify-send done" })))
      eq(false, installed(vim.json.encode({ hooks = { UserPromptSubmit = { { hooks = { { command = "nvim-relay-reply" } } } } } })))
      eq(false, installed("{}"))
      eq(false, installed(vim.json.encode({ hooks = { Stop = { "not a group", { hooks = { 3 } } } } })))
    end)

    it("cannot tell when the settings are missing or not JSON", function()
      eq(nil, installed(nil))
      eq(nil, installed("{ not json"))
      eq(nil, installed("[1, 2]"))
    end)
  end)
end)
