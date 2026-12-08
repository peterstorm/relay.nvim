local discover = require("relay.core.discover")

local HOME = "/home/u"

local function pane(id, window, command, cwd, address)
  return table.concat({ id, window, command, cwd, address or "0:0.0" }, "\t")
end

local function probe(over)
  return vim.tbl_extend("force", {
    cwd = "/home/u/proj",
    home = HOME,
    own_pane = nil,
    tmux = { kind = "absent" },
    registrations = {},
    terminals = {},
    claude_commands = { "claude", ".claude-wrapped" },
  }, over or {})
end

local function panes(raw)
  return { kind = "panes", raw = raw }
end

local function pi_reg(pid, cwd, extra)
  return vim.tbl_extend("force", { v = 1, agent = "pi", pid = pid, cwd = cwd, socket = "/run/relay/pi-" .. pid .. ".sock" }, extra or {})
end

describe("discover.parse_tmux", function()
  it("reads rows and skips malformed lines", function()
    local raw = pane("%1", "@1", "claude", "/home/u/proj") .. "\ngarbage\n" .. pane("%2", "@1", "zsh", "/tmp")
    eq(2, #discover.parse_tmux(raw))
    eq({ pane = "%1", window = "@1", command = "claude", cwd = "/home/u/proj", address = "0:0.0" }, discover.parse_tmux(raw)[1])
  end)
end)

describe("discover.parse_registration", function()
  it("parses a valid registration", function()
    local t = discover.parse_registration(pi_reg(42, "/home/u/proj", { label = "auth work", tmuxPane = "%3" }), HOME)
    eq({ transport = "pi-socket", agent = "pi", socket = "/run/relay/pi-42.sock", pid = 42, cwd = "/home/u/proj", pane = "%3", label = "pi · auth work · %3 · ~/proj" }, t)
  end)

  for name, bad in pairs({
    ["wrong version"] = pi_reg(1, "/a", { v = 2 }),
    ["relative cwd"] = pi_reg(1, "proj"),
    ["fractional pid"] = pi_reg(1.5, "/a"),
    ["not a table"] = "nope",
    ["other agent"] = pi_reg(1, "/a", { agent = "claude" }),
  }) do
    it("rejects " .. name, function()
      eq(nil, discover.parse_registration(bad, HOME))
    end)
  end

  it("ignores a malformed tmux pane id", function()
    eq(nil, discover.parse_registration(pi_reg(1, "/a", { tmuxPane = "3; rm" }), HOME).pane)
  end)
end)

describe("discover.cwd_rank", function()
  it("ranks exact before ancestor", function()
    eq(0, discover.cwd_rank("/home/u/proj", "/home/u/proj", HOME))
    eq(1, discover.cwd_rank("/home/u/proj", "/home/u/proj/src", HOME))
  end)
  it("does not match a descendant, sibling or prefix-sharing dir", function()
    eq(nil, discover.cwd_rank("/home/u/proj/src", "/home/u/proj", HOME))
    eq(nil, discover.cwd_rank("/home/u/other", "/home/u/proj", HOME))
    eq(nil, discover.cwd_rank("/home/u/pro", "/home/u/proj", HOME))
  end)
  it("never matches $HOME or / as an ancestor", function()
    eq(nil, discover.cwd_rank(HOME, "/home/u/proj", HOME))
    eq(nil, discover.cwd_rank("/", "/home/u/proj", HOME))
    eq(0, discover.cwd_rank(HOME, HOME, HOME), "but $HOME is fine as the exact cwd")
    eq(0, discover.cwd_rank("/", "/", HOME), "and so is /")
  end)
end)

describe("discover.rank and resolve", function()
  local tmux = panes(table.concat({
    pane("%1", "@1", "claude", "/home/u/other", "0:1.0"),
    pane("%2", "@2", "claude", "/home/u/proj", "0:2.0"),
    pane("%3", "@3", ".claude-wrapped", "/home/u/proj", "0:3.0"),
    pane("%4", "@3", "nvim", "/home/u/proj", "0:3.1"),
    pane("%5", "@1", "zsh", "/home/u/proj", "0:1.1"),
  }, "\n"))

  local function keys(list)
    return vim.tbl_map(discover.key, list)
  end

  it("finds only Claude panes, matching ones first, same window breaking the tie", function()
    local ranking = discover.rank(probe({ tmux = tmux, own_pane = "%4" }))
    eq({ "tmux:%3", "tmux:%2" }, keys(ranking.matching))
    eq({ "tmux:%1" }, keys(ranking.others))
    eq({ "tmux:%3", "tmux:%2", "tmux:%1" }, keys(discover.all(ranking)))
  end)

  it("includes live Pi sessions and skips dead ones", function()
    local ranking = discover.rank(probe({
      registrations = {
        { decoded = pi_reg(10, "/home/u/proj"), alive = true },
        { decoded = pi_reg(11, "/home/u/proj"), alive = false },
      },
    }))
    eq({ "pi:/run/relay/pi-10.sock" }, keys(ranking.matching))
    eq({}, ranking.others)
  end)

  it("finds Claude in a Neovim terminal", function()
    local ranking = discover.rank(probe({ terminals = { { bufnr = 7, chan = 3, cwd = "/home/u/proj", commands = { "zsh", ".claude-wrapped" } }, { bufnr = 8, chan = 4, commands = { "zsh" } } } }))
    eq({ "term:7" }, keys(discover.all(ranking)))
  end)

  it("counts a terminal whose cwd is unknown as matching", function()
    local ranking = discover.rank(probe({ terminals = { { bufnr = 9, chan = 5, commands = { "claude" } } } }))
    eq({ "term:9" }, keys(ranking.matching))
  end)

  it("uses the single match", function()
    local ranking = discover.rank(probe({ tmux = panes(pane("%2", "@2", "claude", "/home/u/proj")) }))
    eq({ kind = "use", target = ranking.matching[1] }, discover.resolve(nil, ranking))
  end)

  it("asks when several match, offering only the matching ones", function()
    local r = discover.resolve(nil, discover.rank(probe({ tmux = tmux })))
    eq("pick", r.kind)
    eq({ "tmux:%2", "tmux:%3" }, keys(r.options))
  end)

  it("honours a live pin, even one that does not match the cwd", function()
    eq("tmux:%1", discover.key(discover.resolve("tmux:%1", discover.rank(probe({ tmux = tmux }))).target))
  end)

  it("ignores a pin whose session is gone", function()
    local ranking = discover.rank(probe({ tmux = panes(pane("%2", "@2", "claude", "/home/u/proj")) }))
    eq("tmux:%2", discover.key(discover.resolve("tmux:%9", ranking).target))
  end)

  it("reports none when nothing matches", function()
    eq({ kind = "none" }, discover.resolve(nil, discover.rank(probe({ tmux = panes(pane("%1", "@1", "claude", "/home/u/other")) }))))
  end)

  it("is a no-op world without tmux", function()
    eq({ kind = "none" }, discover.resolve(nil, discover.rank(probe())))
  end)

  it("says why when tmux could not be read", function()
    local ranking = discover.rank(probe({ tmux = { kind = "failed", reason = "permission denied" } }))
    eq({ kind = "none", hint = "tmux: permission denied" }, discover.resolve(nil, ranking))
  end)

  it("partitions every target exactly once (property)", function()
    property(200, function(rand)
      local rows, regs = {}, {}
      local dirs = { "/home/u/proj", "/home/u/proj/src", "/home/u", "/", "/home/u/other", "/home/u/projx" }
      for i = 1, rand(0, 6) do
        local cmd = ({ "claude", "zsh", ".claude-wrapped" })[rand(1, 3)]
        rows[#rows + 1] = pane("%" .. i, "@" .. rand(1, 3), cmd, dirs[rand(1, #dirs)])
      end
      for i = 1, rand(0, 3) do
        regs[#regs + 1] = { decoded = pi_reg(100 + i, dirs[rand(1, #dirs)]), alive = rand(1, 2) == 1 }
      end
      return { cwd = dirs[rand(1, 2)], tmux = panes(table.concat(rows, "\n")), registrations = regs, own_pane = "%" .. rand(1, 6) }
    end, function(case)
      local p = probe(case)
      local ranking = discover.rank(p)
      local want = keys(discover.targets(p))
      local got = keys(discover.all(ranking))
      table.sort(want)
      table.sort(got)
      eq(want, got, "same targets")
      for _, t in ipairs(ranking.matching) do
        truthy(discover.cwd_rank(t.cwd, p.cwd, p.home) ~= nil, "matching ones match")
      end
      for _, t in ipairs(ranking.others) do
        eq(nil, discover.cwd_rank(t.cwd, p.cwd, p.home), "others do not")
      end
    end)
  end)
end)

describe("discover.parse_key", function()
  it("reads back every key discover.key makes (property)", function()
    property(300, function(rand)
      local chars = "abc/._-%:0123456789 "
      local function text(min)
        local out = {}
        for _ = 1, rand(min, 12) do
          local i = rand(1, #chars)
          out[#out + 1] = chars:sub(i, i)
        end
        return table.concat(out)
      end
      return ({
        { transport = "pi-socket", socket = "/" .. text(0) },
        { transport = "tmux", pane = "%" .. rand(0, 999) },
        { transport = "nvim-term", bufnr = rand(1, 100000) },
      })[rand(1, 3)]
    end, function(t)
      local k = discover.parse_key(discover.key(t))
      if t.transport == "pi-socket" then
        eq({ kind = "pi", socket = t.socket }, k)
      elseif t.transport == "tmux" then
        eq({ kind = "tmux", pane = t.pane }, k)
      else
        eq({ kind = "term", bufnr = t.bufnr }, k)
      end
    end)
  end)

  it("names nothing for a key discover.key never makes", function()
    for _, key in ipairs({ "", "pi:", "term:x", "term:-1", "term:1.5", "nope:%1", ":%1", "tmux", 42 }) do
      eq(nil, discover.parse_key(key), vim.inspect(key))
    end
    eq(nil, discover.parse_key(nil))
  end)
end)
