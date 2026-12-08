local reply = require("relay.core.reply")

local wire = fixture("replies-v1.json")
local T = 1765190000000 -- a 13-digit epoch time, as reply files carry

---A parsed reply, from a record's fields over sensible defaults.
local function r(over)
  local d = vim.tbl_extend("force", { v = 1, agent = "claude", session = "claude-s", at = T, cwd = "/p", text = "t" }, over or {})
  local parsed = reply.parse((over and over.name) or "f.json", d)
  assert(parsed.ok, parsed.error)
  return parsed.value
end

describe("reply.parse against the shared fixtures", function()
  for _, case in ipairs(wire.valid) do
    it("accepts " .. case.name, function()
      local parsed = reply.parse(case.file, case.record)
      truthy(parsed.ok, parsed.error)
      eq(case.file, parsed.value.name)
      eq(case.record.text, parsed.value.text)
      eq(case.record.tmuxPane, parsed.value.pane)
      eq(case.record.aborted == true, parsed.value.aborted)
    end)
  end
  for _, case in ipairs(wire.invalid) do
    it("refuses " .. case.name, function()
      eq(false, reply.parse("f.json", case.record).ok)
    end)
  end
  for _, case in ipairs(wire.names) do
    it("reads the file name " .. case.file, function()
      local info = reply.name_info(case.file)
      eq(case.session ~= vim.NIL and { session = case.session, at = case.at } or nil, info)
    end)
  end
end)

describe("reply.parse limits", function()
  it("takes text up to the byte limit and refuses one byte more", function()
    truthy(reply.parse("f", { v = 1, agent = "claude", session = "s", at = T, cwd = "/p", text = ("x"):rep(reply.MAX_TEXT_BYTES) }).ok)
    eq(false, reply.parse("f", { v = 1, agent = "claude", session = "s", at = T, cwd = "/p", text = ("x"):rep(reply.MAX_TEXT_BYTES + 1) }).ok)
  end)

  it("counts bytes, not characters", function()
    local text = ("漢"):rep(math.floor(reply.MAX_TEXT_BYTES / 3) + 1)
    eq(false, reply.parse("f", { v = 1, agent = "claude", session = "s", at = T, cwd = "/p", text = text }).ok)
  end)

  it("never throws, whatever it is given (property)", function()
    local values = { 1, 0, -1, 1.5, "", "x", "/p", true, {}, { 1 }, { a = 1 }, vim.NIL }
    local keys = { "v", "agent", "session", "at", "cwd", "text", "prompt", "socket", "tmuxPane", "nvim", "pids", "aborted" }
    property(300, function(rand)
      local d = { v = 1, agent = rand(2) == 1 and "pi" or "claude", session = "s", at = T, cwd = "/p", text = "t" }
      for _ = 1, rand(4) do
        d[keys[rand(#keys)]] = values[rand(#values)]
      end
      return d
    end, function(d)
      local ok, parsed = pcall(reply.parse, "f", d)
      truthy(ok, parsed)
      truthy(parsed.ok == true or type(parsed.error) == "string")
    end)
  end)
end)

describe("reply.belongs", function()
  local pi = r({ agent = "pi", session = "pi-7", socket = "/run/relay/pi-7.sock", tmuxPane = "%3" })
  local in_pane = r({ tmuxPane = "%3" })
  local in_term = r({ nvim = "/srv/nvim", pids = { 900, 800, 42 }, tmuxPane = "%1" })
  local ctx = { servername = "/srv/nvim", term_pids = { [800] = true } }

  it("matches a Pi session by its socket, not its pane", function()
    truthy(reply.belongs(pi, "pi:/run/relay/pi-7.sock", ctx))
    eq(false, reply.belongs(pi, "pi:/run/relay/pi-8.sock", ctx))
    eq(false, reply.belongs(pi, "tmux:%3", ctx))
  end)

  it("matches Claude in a tmux pane by the pane", function()
    truthy(reply.belongs(in_pane, "tmux:%3", ctx))
    eq(false, reply.belongs(in_pane, "tmux:%4", ctx))
  end)

  it("does not take Claude in a Neovim terminal for the pane Neovim runs in", function()
    eq(false, reply.belongs(in_term, "tmux:%1", ctx))
  end)

  it("matches Claude in this Neovim's terminal by servername and process tree", function()
    truthy(reply.belongs(in_term, "term:5", ctx))
    eq(false, reply.belongs(in_term, "term:5", { servername = "/other", term_pids = ctx.term_pids }))
    eq(false, reply.belongs(in_term, "term:5", { servername = "/srv/nvim", term_pids = { [1] = true } }))
    eq(false, reply.belongs(in_term, "term:5", { servername = "/srv/nvim" }))
  end)

  it("belongs to nothing without a pin", function()
    eq(false, reply.belongs(pi, nil, ctx))
  end)
end)

describe("reply.answers", function()
  local function at(t)
    return { at = t }
  end

  it("is true when the pin is still the send's target and a reply is from after the send", function()
    local armed = { key = "term:1", since = T }
    eq(true, reply.answers(armed, "term:1", { at(T - 5), at(T) }))
    eq(false, reply.answers(armed, "term:1", { at(T - 5) }), "only replies from before the send")
    eq(false, reply.answers(armed, "term:2", { at(T + 5) }), "re-pinned since the send")
    eq(false, reply.answers(nil, "term:1", { at(T + 5) }), "no send")
    eq(false, reply.answers(armed, "term:1", {}))
  end)
end)

describe("reply.expired", function()
  local day = 24 * 60 * 60 * 1000
  it("expires after keep_days, not at it", function()
    eq(false, reply.expired(0, 7 * day, 7))
    truthy(reply.expired(0, 7 * day + 1, 7))
  end)
end)

describe("reply.render", function()
  local clock = function(at)
    return "t" .. (at - T) -- times relative to T keep the expectations short
  end

  it("renders oldest first, each a section with its prompt quoted", function()
    local lines, sections = reply.render({
      r({ at = T + 2, name = "b", text = "second" }),
      r({ at = T + 1, name = "a", prompt = "Explain this\n\nsrc/a.lua:1-2", text = "first\nanswer" }),
    }, clock)
    eq({
      "## claude · t1",
      "",
      "> Explain this",
      ">",
      "> src/a.lua:1-2",
      "",
      "first",
      "answer",
      "",
      "## claude · t2",
      "",
      "second",
      "",
    }, lines)
    eq({ 1, 9 }, { sections[1].first, sections[1].last })
    eq({ 10, 13 }, { sections[2].first, sections[2].last })
    eq("a", reply.section_at(sections, 4).reply.name)
    eq("b", reply.section_at(sections, 10).reply.name)
    eq(nil, reply.section_at(sections, 14))
  end)

  it("marks stopped and truncated replies, and shortens long prompts", function()
    local lines = reply.render({ r({ aborted = true, truncated = true, prompt = "1\n2\n3\n4\n5\n6" }) }, clock)
    eq("## claude · t0 · stopped · truncated", lines[1])
    eq({ "> 1", "> 2", "> 3", "> 4", "> … (2 more lines)" }, vim.list_slice(lines, 3, 7))
  end)

  it("gives every line to exactly one section, in order (property)", function()
    property(100, function(rand)
      local list = {}
      for i = 1, rand(6) do
        list[i] = r({ at = T + rand(5), name = "n" .. i, text = ("x\n"):rep(rand(3)) .. "y", prompt = rand(2) == 1 and "q" or nil })
      end
      return list
    end, function(list)
      local lines, sections = reply.render(list, clock)
      local expect = 1
      for _, s in ipairs(sections) do
        eq(expect, s.first)
        expect = s.last + 1
      end
      eq(#lines + 1, expect)
    end)
  end)
end)

describe("reply.headline", function()
  it("is the prompt's first line, else the text's", function()
    eq("Explain this", reply.headline(r({ prompt = "\nExplain this\nmore" })))
    eq("answer", reply.headline(r({ text = "answer\nmore" })))
  end)
end)
