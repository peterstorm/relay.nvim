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
    tmux = nil,
    registrations = {},
    terminals = {},
    claude_commands = { "claude", ".claude-wrapped" },
  }, over or {})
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
    eq(0, discover.cwd_rank(HOME, HOME, HOME))
  end)
end)

describe("discover.rank and resolve", function()
  local tmux = table.concat({
    pane("%1", "@1", "claude", "/home/u/other", "0:1.0"),
    pane("%2", "@2", "claude", "/home/u/proj", "0:2.0"),
    pane("%3", "@3", ".claude-wrapped", "/home/u/proj", "0:3.0"),
    pane("%4", "@3", "nvim", "/home/u/proj", "0:3.1"),
    pane("%5", "@1", "zsh", "/home/u/proj", "0:1.1"),
  }, "\n")

  it("finds only Claude panes, matching ones first, same window breaking the tie", function()
    local ranked, matched = discover.rank(probe({ tmux = tmux, own_pane = "%4" }))
    eq({ "tmux:%3", "tmux:%2", "tmux:%1" }, vim.tbl_map(discover.key, ranked))
    eq(2, matched)
  end)

  it("includes live Pi sessions and skips dead ones", function()
    local ranked, matched = discover.rank(probe({
      registrations = {
        { decoded = pi_reg(10, "/home/u/proj"), alive = true },
        { decoded = pi_reg(11, "/home/u/proj"), alive = false },
      },
    }))
    eq({ "pi:/run/relay/pi-10.sock" }, vim.tbl_map(discover.key, ranked))
    eq(1, matched)
  end)

  it("finds Claude in a Neovim terminal", function()
    local ranked = discover.rank(probe({ terminals = { { bufnr = 7, chan = 3, cwd = "/home/u/proj", commands = { "zsh", ".claude-wrapped" } }, { bufnr = 8, chan = 4, commands = { "zsh" } } } }))
    eq({ "term:7" }, vim.tbl_map(discover.key, ranked))
  end)

  it("uses the single match", function()
    local ranked, matched = discover.rank(probe({ tmux = pane("%2", "@2", "claude", "/home/u/proj") }))
    eq({ kind = "use", target = ranked[1] }, discover.resolve(nil, ranked, matched))
  end)

  it("asks when several match", function()
    local ranked, matched = discover.rank(probe({ tmux = tmux }))
    local r = discover.resolve(nil, ranked, matched)
    eq("pick", r.kind)
    eq(2, #r.options)
  end)

  it("honours a live pin, even one that does not match the cwd", function()
    local ranked, matched = discover.rank(probe({ tmux = tmux }))
    eq("tmux:%1", discover.key(discover.resolve("tmux:%1", ranked, matched).target))
  end)

  it("ignores a pin whose session is gone", function()
    local ranked, matched = discover.rank(probe({ tmux = pane("%2", "@2", "claude", "/home/u/proj") }))
    eq("tmux:%2", discover.key(discover.resolve("tmux:%9", ranked, matched).target))
  end)

  it("reports none when nothing matches", function()
    local ranked, matched = discover.rank(probe({ tmux = pane("%1", "@1", "claude", "/home/u/other") }))
    eq({ kind = "none" }, discover.resolve(nil, ranked, matched))
  end)

  it("is a no-op world without tmux", function()
    eq({ kind = "none" }, discover.resolve(nil, discover.rank(probe())))
  end)
end)
