-- The orchestrator's policies, run against fake ports: which target, what reaches the
-- caller, when the pin is cleared, which items leave the basket.
local App = require("relay.app")
local result = require("relay.core.result")

local CONFIG = { questions = { "Explain this" }, claude_commands = { "claude" } }

---A fake world: Claude terminals in /p (by bufnr), and every effect recorded.
---Deliveries stay pending until the test answers them, so mid-flight edits can be tested.
local function world(opts)
  opts = opts or {}
  local w = { pin = opts.pin, notes = {}, deliveries = {}, picker = {}, asked = {} }
  local terminals = vim.tbl_map(function(n)
    return { bufnr = n, chan = n, cwd = "/p", commands = { "claude" } }
  end, opts.terminals or { 1 })
  w.ports = {
    probe = function()
      return { cwd = "/p", home = "/h", tmux = { kind = opts.tmux_failed and "failed" or "absent", reason = opts.tmux_failed }, registrations = {}, terminals = terminals, claude_commands = { "claude" } }
    end,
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
    show_basket = function() end,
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
    cwd = "/p",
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
    eq({ { kind = "ref", path = "c.lua", range = { first = 1, last = 2 } } }, w.app.basket().items)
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
    eq({ "b.lua" }, vim.tbl_map(function(i)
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
