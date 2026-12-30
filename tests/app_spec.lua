-- The orchestrator's policies, run against fake ports: which target, what reaches the
-- caller, when the pin is cleared, which items leave the basket.
local App = require("relay.app")
local result = require("relay.core.result")

local CONFIG = { questions = { "Explain this" }, claude_commands = { "claude" }, prefix = ",a", replies = { auto_open = true } }

---A fake world: Claude terminals in /p (by bufnr), and every effect recorded.
---Deliveries stay pending until the test answers them, so mid-flight edits can be tested.
local function world(opts)
  opts = opts or {}
  local w = { pin = opts.pin, notes = {}, deliveries = {}, picker = {}, asked = {}, now = 1000, tab = 1, extra_tabs = {}, open = {}, rendered = {}, shown = {}, basket_actions = nil }
  local terminals = vim.tbl_map(function(n)
    return { bufnr = n, chan = n, cwd = opts.agent_cwd or "/p", commands = { "claude" } }
  end, opts.terminals or { 1 })
  w.ports = {
    probe = function()
      return { cwd = "/p", home = "/h", tmux = { kind = opts.tmux_failed and "failed" or "absent", reason = opts.tmux_failed }, registrations = {}, terminals = terminals, claude_commands = { "claude" } }
    end,
    source = opts.source or function() end,
    adapters = {
      ["nvim-term"] = {
        deliver = function(target, p, text, _, cb)
          w.deliveries[#w.deliveries + 1] = { key = "term:" .. target.bufnr, payload = p, text = text, answer = cb }
        end,
      },
    },
    pick_target = function(options, _, cb)
      w.picker[#w.picker + 1] = vim.tbl_map(function(t)
        return t.bufnr
      end, options)
      cb(opts.pick and options[opts.pick] or nil)
    end,
    ask_question = function(_, allow_none, cb)
      w.asked[#w.asked + 1] = allow_none
      cb(opts.answer or { kind = "dismissed" })
    end,
    show_basket = function(_, actions)
      w.basket_actions = actions
    end,
    pick_reply = function(list, cb)
      w.offered = list
      cb(opts.pick_reply and list[opts.pick_reply] or nil)
    end,
    tabs = function()
      return vim.list_extend({ { tab = 1, pin = w.pin } }, w.extra_tabs)
    end,
    tab = function()
      return w.tab
    end,
    view = {
      render = function(tab, title, lines, sections)
        w.rendered[tab] = { title = title, lines = lines, sections = sections }
      end,
      open = function(tab, focus)
        w.open[tab] = { focus = focus }
      end,
      close = function(tab)
        w.open[tab] = nil
      end,
      is_open = function(tab)
        return w.open[tab] ~= nil
      end,
      show_one = function(r, lines)
        w.shown[#w.shown + 1] = { name = r.name, lines = lines }
      end,
    },
    reply_context = function(key)
      return { servername = "/srv", term_pids = key == "term:1" and { [500] = true } or {} }
    end,
    now = function()
      return w.now
    end,
    clock = function(at)
      return "t" .. at
    end,
    pin = {
      get = function()
        return w.pin
      end,
      set = function(key)
        w.pin = key
      end,
    },
    notify = function(msg, level)
      w.notes[#w.notes + 1] = { msg = msg, level = level }
    end,
  }
  w.app = App.new(CONFIG, w.ports)
  ---The last delivery, answered with r.
  function w.answer(r)
    w.deliveries[#w.deliveries].answer(r)
  end
  function w.errors()
    return #vim.tbl_filter(function(n)
      return n.level == vim.log.levels.ERROR
    end, w.notes)
  end
  return w
end

local function ref(path)
  return { kind = "ref", path = path, range = { first = 1, last = 2 } }
end

local function snap(text, over)
  return vim.tbl_extend("force", {
    path = "/p/a.lua",
    buftype = "",
    filetype = "lua",
    modified = false,
    on_disk = true,
    range = { first = 1, last = 2 },
    text = text or "x",
    partial = false,
    force_text = false,
  }, over or {})
end

local function capture()
  local box = {}
  return box, function(r)
    box[#box + 1] = r
  end
end

local GONE = result.err({ kind = "target_gone", label = "claude" })
local FAILED = result.err({ kind = "transport_failed", message = "boom" })
local UNCONFIRMED = result.err({ kind = "unconfirmed", label = "pi", timeout_ms = 10 })

describe("a buffer another plugin speaks for", function()
  local sourced = { kind = "text", origin = "#7:a.lua:1-2", lang = "diff", text = "+x", note = "PR #7" }

  it("sends, asks about and collects the plugin's item, not relay's own", function()
    local w = world({
      source = function()
        return result.ok(sourced)
      end,
      answer = { kind = "question", text = "Why?" },
    })
    w.app.draft(snap())
    w.app.ask(snap())
    w.app.add(snap())
    eq({ sourced }, w.deliveries[1].payload.items)
    eq({ sourced }, w.deliveries[2].payload.items)
    eq("Why?", w.deliveries[2].payload.question)
    eq({ sourced }, w.app.basket().items)
  end)

  it("sends nothing, says why and asks no question when the plugin cannot answer", function()
    local w = world({
      source = function()
        return result.err({ kind = "source_failed", source = "reviews", message = "no diff" })
      end,
    })
    w.app.draft(snap())
    w.app.ask(snap())
    w.app.add(snap())
    eq({ 0, 0, 0, 3 }, { #w.deliveries, #w.asked, #w.app.basket().items, w.errors() })
    eq("relay: nothing sent, reviews: no diff", w.notes[1].msg)
  end)

  it("is asked with the selection, and a buffer it does not know goes as relay's own item", function()
    local seen
    local w = world({
      source = function(s)
        seen = s
      end,
    })
    w.app.draft(snap("x", { buf = 7 }))
    eq(7, seen.buf)
    eq("ref", w.deliveries[1].payload.items[1].kind)
  end)
end)

describe("app.send", function()
  it("delivers to the single match, pins it, and tells the caller once", function()
    local w = world()
    local done, on_done = capture()
    w.app.send({ ref("a.lua") }, { delivery = "draft" }, on_done)
    eq(1, #w.deliveries)
    eq("a.lua:1-2\n", w.deliveries[1].text)
    eq("term:1", w.pin)
    eq({}, done, "not before the adapter answers")
    w.answer(result.ok(nil))
    eq({ { ok = true } }, done)
  end)

  it("tells the caller when there is no session, with the reason tmux gave", function()
    local w = world({ terminals = {}, tmux_failed = "permission denied" })
    local done, on_done = capture()
    w.app.send({ ref("a.lua") }, { delivery = "draft" }, on_done)
    eq({ result.err({ kind = "no_target", cwd = "/p", hint = "tmux: permission denied" }) }, done)
    eq(0, #w.deliveries)
    eq(1, w.errors())
  end)

  it("tells the caller a dismissed picker cancelled, quietly", function()
    local w = world({ terminals = { 1, 2 } })
    local done, on_done = capture()
    w.app.send({ ref("a.lua") }, { delivery = "draft" }, on_done)
    eq({ { 1, 2 } }, w.picker)
    eq({ result.err({ kind = "cancelled" }) }, done)
    eq(0, #w.deliveries, "the adapter is never called")
    eq(nil, w.pin)
    eq(0, w.errors())
  end)

  it("delivers to and pins the target picked", function()
    local w = world({ terminals = { 1, 2 }, pick = 2 })
    w.app.send({ ref("a.lua") }, { delivery = "draft" })
    eq("term:2", w.deliveries[1].key)
    eq("term:2", w.pin)
  end)

  it("uses the pin without asking", function()
    local w = world({ terminals = { 1, 2 }, pin = "term:2" })
    w.app.send({ ref("a.lua") }, { delivery = "draft" })
    eq({}, w.picker)
    eq("term:2", w.deliveries[1].key)
  end)

  it("names files from the agent's directory, not Neovim's", function()
    local above = world({ agent_cwd = "/" , pin = "term:1" })
    above.app.draft(snap())
    eq("p/a.lua:1-2\n", above.deliveries[1].text)
    -- another worktree, pinned by hand: a relative path would be that worktree's own file
    local elsewhere = world({ agent_cwd = "/p-other", pin = "term:1" })
    elsewhere.app.draft(snap())
    eq("/p/a.lua:1-2\n", elsewhere.deliveries[1].text)
  end)

  it("forgets the pin when its session is gone", function()
    local w = world({ pin = "term:1" })
    local done, on_done = capture()
    w.app.send({ ref("a.lua") }, { delivery = "draft" }, on_done)
    w.answer(GONE)
    eq(nil, w.pin)
    eq({ GONE }, done)
  end)

  it("keeps a pin repointed while the send was in flight", function()
    local w = world({ terminals = { 1, 2 }, pin = "term:1" })
    w.app.send({ ref("a.lua") }, { delivery = "draft" })
    w.pin = "term:2"
    w.answer(GONE)
    eq("term:2", w.pin)
  end)

  it("keeps the pin on any other failure", function()
    local w = world({ pin = "term:1" })
    w.app.send({ ref("a.lua") }, { delivery = "draft" })
    w.answer(FAILED)
    eq("term:1", w.pin)
    eq(1, w.errors())
  end)

  it("refuses no items before looking for a session", function()
    local w = world()
    local done, on_done = capture()
    w.app.send({}, { delivery = "draft" }, on_done)
    eq({ result.err({ kind = "nothing_to_send" }) }, done)
    eq(0, #w.deliveries)
  end)
end)

describe("app modes", function()
  it("draft refuses an empty selection without sending", function()
    local w = world()
    w.app.draft(snap("  ", { force_text = true }))
    eq(0, #w.deliveries)
    eq(1, w.errors())
  end)

  it("ask submits with the question picked", function()
    local w = world({ answer = { kind = "question", text = "Explain this" } })
    w.app.ask(snap())
    eq({ false }, w.asked, "no question-less ask")
    eq("submit", w.deliveries[1].payload.delivery)
    eq("Explain this\n\na.lua:1-2", w.deliveries[1].text)
  end)

  it("ask with a dismissed question sends nothing", function()
    local w = world()
    w.app.ask(snap())
    eq(0, #w.deliveries)
  end)

  it("steer carries its urgency", function()
    local w = world()
    w.app.ask(snap(), { question = "stop", urgency = "steer" })
    eq("steer", w.deliveries[1].payload.urgency)
  end)
end)

describe("app.flush", function()
  local function filled(w, ...)
    for _, path in ipairs({ ... }) do
      w.app.add(snap("x", { path = "/p/" .. path }))
    end
  end

  it("removes the sent items once delivered, keeping those added in flight", function()
    local w = world()
    filled(w, "a.lua", "b.lua")
    local done, on_done = capture()
    w.app.flush("Q", on_done)
    filled(w, "c.lua")
    w.answer(result.ok(nil))
    eq({ { kind = "ref", path = "/p/c.lua", range = { first = 1, last = 2 } } }, w.app.basket().items)
    eq({ { ok = true } }, done)
  end)

  for name, failure in pairs({ failed = FAILED, gone = GONE, unconfirmed = UNCONFIRMED }) do
    it("keeps every item when the delivery " .. name, function()
      local w = world()
      filled(w, "a.lua", "b.lua")
      local done, on_done = capture()
      w.app.flush("Q", on_done)
      w.answer(failure)
      eq(2, #w.app.basket().items)
      eq({ failure }, done)
    end)
  end

  it("keeps the basket when no session is found", function()
    local w = world({ terminals = {} })
    filled(w, "a.lua")
    w.app.flush("Q")
    eq(1, #w.app.basket().items)
  end)

  it("refuses an empty basket", function()
    local w = world()
    local done, on_done = capture()
    w.app.flush("Q", on_done)
    eq({ result.err({ kind = "empty_basket" }) }, done)
  end)

  it("offers sending without a question", function()
    local w = world({ answer = { kind = "none" } })
    filled(w, "a.lua")
    w.app.flush()
    eq({ true }, w.asked)
    eq("a.lua:1-2", w.deliveries[1].text)
  end)

  it("tells the caller a dismissed question cancelled", function()
    local w = world()
    filled(w, "a.lua")
    local done, on_done = capture()
    w.app.flush(nil, on_done)
    eq({ result.err({ kind = "cancelled" }) }, done)
    eq(0, #w.deliveries)
  end)
end)

describe("app basket edits", function()
  it("adds idempotently, drops by position, clears, and shows the count", function()
    local w = world()
    w.app.add(snap("x", { path = "/p/a.lua" }))
    w.app.add(snap("x", { path = "/p/a.lua" }))
    w.app.add(snap("x", { path = "/p/b.lua" }))
    eq("relay 2", w.app.status())
    w.app.drop(5)
    eq(1, w.errors(), "out of range is reported")
    w.app.drop(1)
    eq({ "/p/b.lua" }, vim.tbl_map(function(i)
      return i.path
    end, w.app.basket().items))
    w.app.clear()
    eq("", w.app.status())
  end)
end)

describe("app.pick_target", function()
  it("offers every session, matching ones first, and pins the choice", function()
    local w = world({ terminals = { 1, 2 }, pick = 2 })
    w.app.pick_target()
    eq({ { 1, 2 } }, w.picker)
    eq("term:2", w.pin)
  end)

  it("reports no session at all", function()
    local w = world({ terminals = {} })
    w.app.pick_target()
    eq({}, w.picker)
    eq(1, w.errors())
  end)
end)


---A reply from Claude in this Neovim's terminal 1 (term_pids holds 500), or from elsewhere.
local function term_reply(name, at, over)
  return vim.tbl_extend("force", {
    name = name,
    agent = "claude",
    session = "claude-s",
    at = at,
    cwd = "/p",
    text = "answer " .. name,
    nvim = "/srv",
    pids = { 500 },
    aborted = false,
    truncated = false,
  }, over or {})
end

local function delivered(w)
  w.app.send({ ref("a.lua") }, { delivery = "submit" })
  w.answer(result.ok())
end

describe("app replies", function()
  it("opens the view, without taking focus, on the first reply after a send", function()
    local w = world()
    delivered(w)
    w.now = 2000
    w.app.on_replies({ term_reply("r1", 1500) })
    eq({ focus = false }, w.open[1])
    eq("claude · nvim terminal 1 · /p", w.rendered[1].title)
    eq("## claude · t1500", w.rendered[1].lines[1])
  end)

  it("does not open for a reply older than the send, nor for another session's", function()
    local w = world()
    w.now = 5000
    delivered(w)
    w.app.on_replies({ term_reply("old", 4000), term_reply("other", 6000, { pids = { 1 } }) })
    eq(nil, w.open[1])
    eq(2, #w.app.replies())
  end)

  it("opens once per send: a closed view stays closed until the next send", function()
    local w = world()
    delivered(w)
    w.app.on_replies({ term_reply("r1", 2000) })
    w.ports.view.close(1)
    w.app.on_replies({ term_reply("r2", 3000) })
    eq(nil, w.open[1])
    w.now = 3500
    delivered(w)
    w.app.on_replies({ term_reply("r3", 4000) })
    truthy(w.open[1])
  end)

  it("keeps an open view following its session, typed-in turns included", function()
    local w = world({ pin = "term:1" })
    w.app.toggle_replies()
    eq({ focus = true }, w.open[1])
    eq("_No replies yet from term:1._", w.rendered[1].lines[1])
    w.app.on_replies({ term_reply("r1", 2000) })
    w.app.on_replies({ term_reply("r2", 3000) })
    eq(2, #w.rendered[1].sections)
  end)

  it("notifies instead of opening when auto_open is off", function()
    local w = world()
    w.app = require("relay.app").new(vim.tbl_deep_extend("force", CONFIG, { replies = { auto_open = false } }), w.ports)
    delivered(w)
    w.app.on_replies({ term_reply("r1", 2000) })
    eq(nil, w.open[1])
    eq("relay: claude replied · ,ar to read", w.notes[#w.notes].msg)
  end)

  it("hears each reply once, whatever order batches arrive in", function()
    local w = world({ pin = "term:1" })
    w.app.on_replies({ term_reply("b", 2000), term_reply("a", 1000) })
    w.app.on_replies({ term_reply("a", 1000) })
    eq({ "a", "b" }, vim.tbl_map(function(r)
      return r.name
    end, w.app.replies()))
  end)

  it("redraws an open view for the new session when the tab is re-pinned", function()
    local w = world({ terminals = { 1, 2 }, pin = "term:1", pick = 2 })
    w.app.toggle_replies()
    w.app.pick_target()
    eq("term:2", w.pin)
    eq("claude · nvim terminal 2 · /p", w.rendered[1].title)
    truthy(w.rendered[1].lines[1]:find("No replies yet", 1, true))
  end)

  it("updates every tab the reply belongs to, not only the current one", function()
    local w = world({ pin = "term:9" })
    w.extra_tabs = { { tab = 2, pin = "term:1" } }
    w.open[2] = { focus = false }
    w.app.on_replies({ term_reply("r1", 2000) })
    eq(1, #w.rendered[2].sections)
    eq(nil, w.rendered[1])
  end)

  it("finds a session for the view when the tab has none, as a send would", function()
    local w = world()
    w.app.toggle_replies()
    eq("term:1", w.pin)
    eq({ focus = true }, w.open[1])
    w.app.toggle_replies()
    eq(nil, w.open[1])
  end)

  it("offers the history newest first and opens the chosen reply on its own", function()
    local w = world({ pick_reply = 1 })
    w.app.reply_history()
    eq("relay: no replies yet", w.notes[#w.notes].msg)
    w.app.on_replies({ term_reply("a", 1000), term_reply("b", 2000) })
    w.app.reply_history()
    eq({ "b", "a" }, vim.tbl_map(function(r)
      return r.name
    end, w.offered))
    eq("b", w.shown[1].name)
    eq("## claude · t2000", w.shown[1].lines[1])
  end)

  it("gives pickers the newest reply of each target", function()
    local w = world({ pin = "term:1" })
    w.app.on_replies({ term_reply("a", 1000), term_reply("b", 2000) })
    eq("b", w.app.last_reply({ transport = "nvim-term", bufnr = 1 }).name)
    eq(nil, w.app.last_reply({ transport = "nvim-term", bufnr = 2 }))
  end)

  ---n replies from terminal 1, named r001…, at 10, 20, …
  local function many(n, first)
    local list = {}
    for i = first or 1, (first or 1) + n - 1 do
      list[#list + 1] = term_reply(("r%03d"):format(i), i * 10)
    end
    return list
  end

  local function names(list)
    return vim.tbl_map(function(r)
      return r.name
    end, list)
  end

  it("remembers the newest 500 replies, and forgets the names of those it dropped", function()
    local w = world({ pin = "term:9" })
    w.app.on_replies(many(505))
    local heard = names(w.app.replies())
    eq(500, #heard)
    eq({ "r006", "r505" }, { heard[1], heard[500] })
    w.app.on_replies({ term_reply("r001", 10) }) -- heard again: older than everything kept, so dropped again
    eq("r006", w.app.replies()[1].name)
    w.app.on_replies(many(1, 506))
    eq({ 500, "r007", "r506" }, { #w.app.replies(), w.app.replies()[1].name, w.app.replies()[500].name })
  end)

  it("shows a session's newest 50 replies in its view", function()
    local w = world({ pin = "term:1" })
    w.app.toggle_replies()
    w.app.on_replies(many(60))
    eq(50, #w.rendered[1].sections)
    eq("## claude · t110", w.rendered[1].lines[1], "the oldest shown is the 11th")
  end)

  it("opens the view of the tab that sent, even when another tab is current by the time it is delivered", function()
    local w = world()
    w.extra_tabs = { { tab = 2 } }
    w.app.send({ ref("a.lua") }, { delivery = "submit" })
    w.tab = 2
    w.answer(result.ok())
    w.app.on_replies({ term_reply("r1", 2000) })
    eq({ focus = false }, w.open[1])
    eq(nil, w.open[2])
  end)

  it("forgets a send whose tab closed, so a new tab with the same number does not open on its answer", function()
    local w = world({ pin = "term:9" })
    w.extra_tabs = { { tab = 2, pin = "term:1" } }
    w.tab = 2
    delivered(w)
    w.extra_tabs = {}
    w.app.on_replies({ term_reply("unrelated", 1500, { pids = { 1 } }) })
    w.extra_tabs = { { tab = 2, pin = "term:1" } }
    w.app.on_replies({ term_reply("r1", 2000) })
    eq(nil, w.open[2])
  end)

  it("does not open for a session the tab was re-pinned to after the send", function()
    local w = world({ terminals = { 1, 2 }, pin = "term:1" })
    w.ports.reply_context = function(key)
      return { servername = "/srv", term_pids = key == "term:2" and { [600] = true } or { [500] = true } }
    end
    delivered(w)
    w.pin = "term:2"
    w.app.on_replies({ term_reply("r1", 2000, { pids = { 600 } }) })
    eq(nil, w.open[1])
    eq(0, #vim.tbl_filter(function(n)
      return n.msg:find("replied", 1, true) ~= nil
    end, w.notes))
  end)

  it("reports, and opens nothing, when the view has no session to show", function()
    local w = world({ terminals = {} })
    w.app.toggle_replies()
    eq(nil, w.open[1])
    eq(1, w.errors())
  end)

  it("finds the terminal replies to this Neovim that no tab claims", function()
    local w = world({ pin = "term:1" })
    local tmux = term_reply("tmux", 4000, { pane = "%3" })
    tmux.nvim, tmux.pids = nil, nil
    w.app.on_replies({
      term_reply("claimed", 1000),
      term_reply("stray", 2000, { pids = { 1 } }),
      term_reply("other-nvim", 3000, { nvim = "/elsewhere", pids = { 1 } }),
      tmux,
    })
    eq({ "stray" }, names(w.app.stray("/srv")))
    eq({}, w.app.stray("/nobody"))
  end)
end)

describe("app basket actions", function()
  it("hands the basket view drop, clear and flush, and reopens it after a drop", function()
    local w = world()
    w.app.add(snap("x", { path = "/p/a.lua" }))
    w.app.add(snap("y", { path = "/p/b.lua" }))
    w.app.show_basket()
    local first = w.basket_actions
    first.drop(1)
    eq(1, #w.app.basket().items)
    truthy(w.basket_actions ~= first, "the view should have been shown again")
    w.basket_actions.clear()
    eq(0, #w.app.basket().items)
  end)
end)
