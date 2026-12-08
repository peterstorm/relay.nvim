-- The orchestrator: capture → item → payload → target → adapter, plus the basket and the
-- tab's pin. Every effect goes through a port, so the policies here (when a pin is cleared,
-- which items leave the basket, what reaches the caller) run against fakes in tests.

local basket = require("relay.core.basket")
local discover = require("relay.core.discover")
local item = require("relay.core.item")
local payload = require("relay.core.payload")
local render = require("relay.core.render")
local result = require("relay.core.result")

---One transport. Every adapter takes the same arguments and answers exactly once.
---@class relay.Adapter
---@field deliver fun(target: relay.Target, p: relay.Payload, text: string, config: relay.Config, cb: fun(r: relay.Result))

---Everything the orchestrator does to the world.
---@class relay.Ports
---@field probe fun(config: relay.Config): relay.Probe
---@field adapters table<string, relay.Adapter> keyed by `target.transport`
---@field pick_target fun(options: relay.Target[], prompt: string, cb: fun(target: relay.Target?))
---@field ask_question fun(presets: string[], allow_none: boolean, cb: fun(answer: relay.Answer))
---@field show_basket fun(b: relay.Basket)
---@field pin { get: fun(): string?, set: fun(key: string?) } the tab's pinned target key
---@field notify fun(msg: string, level: integer)

---@class relay.App
---@field send fun(items: relay.Item[], opts: relay.PayloadOptions, on_done: fun(r: relay.Result)?)
---@field draft fun(snap: relay.Snapshot)
---@field ask fun(snap: relay.Snapshot, opts: { question: string?, urgency: relay.Urgency? }?)
---@field add fun(snap: relay.Snapshot)
---@field flush fun(question: string?, on_done: fun(r: relay.Result)?)
---@field show_basket fun()
---@field drop fun(index: integer)
---@field clear fun()
---@field basket fun(): relay.Basket
---@field pick_target fun()
---@field status fun(): string

local M = {}

local function noop() end

---@param config relay.Config
---@param ports relay.Ports
---@param initial relay.Basket? carried over when setup builds a new app
---@return relay.App
function M.new(config, ports, initial)
  local held = initial or basket.empty()
  local app = {}

  local function notify_err(e)
    ports.notify("relay: " .. result.describe(e), vim.log.levels.ERROR)
  end

  local function notify_info(msg)
    ports.notify("relay: " .. msg, vim.log.levels.INFO)
  end

  ---Report an error unless it was the person's own choice, then hand it to the caller.
  ---@param e relay.Error
  ---@param on_done fun(r: relay.Result)
  local function fail(e, on_done)
    if not result.is_quiet(e) then
      notify_err(e)
    end
    on_done(result.err(e))
  end

  ---@param target relay.Target
  local function pin(target)
    ports.pin.set(discover.key(target))
  end

  ---Resolve the tab's target; `on_fail` hears no_target or cancelled.
  ---@param on_target fun(target: relay.Target)
  ---@param on_fail fun(e: relay.Error)
  local function with_target(on_target, on_fail)
    local probe = ports.probe(config)
    local resolution = discover.resolve(ports.pin.get(), discover.rank(probe))
    if resolution.kind == "use" then
      pin(resolution.target)
      on_target(resolution.target)
    elseif resolution.kind == "pick" then
      ports.pick_target(resolution.options, "Send to", function(target)
        if target == nil then
          return on_fail({ kind = "cancelled" })
        end
        pin(target)
        on_target(target)
      end)
    elseif resolution.kind == "none" then
      on_fail({ kind = "no_target", cwd = probe.cwd, hint = resolution.hint })
    end
  end

  ---Send items to the tab's target. The public entry point other plugins build on:
  ---`on_done` is called exactly once, whatever happens.
  function app.send(items, opts, on_done)
    on_done = on_done or noop
    local built = payload.new(items, opts)
    if not built.ok then
      return fail(built.error, on_done)
    end
    local p = built.value
    with_target(function(target)
      local adapter = assert(ports.adapters[target.transport], "no adapter for transport " .. tostring(target.transport))
      adapter.deliver(target, p, render.render(p), config, function(r)
        if r.ok then
          notify_info("→ " .. target.label)
          return on_done(r)
        end
        -- A dead pinned session would swallow every later send; forget it.
        if r.error.kind == "target_gone" and ports.pin.get() == discover.key(target) then
          ports.pin.set(nil)
        end
        fail(r.error, on_done)
      end)
    end, function(e)
      fail(e, on_done)
    end)
  end

  ---@param snap relay.Snapshot
  ---@return relay.Item?
  local function item_of(snap)
    local r = item.from_snapshot(snap)
    if not r.ok then
      notify_err(r.error)
      return nil
    end
    return r.value
  end

  ---Mode 1: fill the agent's input; you finish the question there.
  function app.draft(snap)
    local it = item_of(snap)
    if it then
      app.send({ it }, { delivery = "draft" })
    end
  end

  ---Mode 2: ask from Neovim and submit at once.
  function app.ask(snap, opts)
    opts = opts or {}
    local it = item_of(snap)
    if not it then
      return
    end
    local function go(question)
      app.send({ it }, { delivery = "submit", question = question, urgency = opts.urgency })
    end
    if opts.question and vim.trim(opts.question) ~= "" then
      return go(opts.question)
    end
    ports.ask_question(config.questions, false, function(answer)
      if answer.kind == "question" then
        go(answer.text)
      end
    end)
  end

  ---Mode 3: collect into the basket.
  function app.add(snap)
    local it = item_of(snap)
    if not it then
      return
    end
    local before = basket.size(held)
    held = basket.add(held, it)
    notify_info(basket.size(held) == before and ("already in the basket (%d)"):format(before) or ("basket: %d"):format(basket.size(held)))
  end

  ---Mode 3: send the basket as one message. Sent items leave the basket only once delivery
  ---is confirmed; items added while the send is in flight stay.
  function app.flush(question, on_done)
    on_done = on_done or noop
    local sending = vim.deepcopy(held.items)
    if #sending == 0 then
      return fail({ kind = "empty_basket" }, on_done)
    end
    local function go(q)
      app.send(sending, { delivery = "submit", question = q }, function(r)
        if r.ok then
          held = basket.without(held, sending)
        end
        on_done(r)
      end)
    end
    if question and vim.trim(question) ~= "" then
      return go(question)
    end
    ports.ask_question(config.questions, true, function(answer)
      if answer.kind == "question" then
        go(answer.text)
      elseif answer.kind == "none" then
        go(nil)
      else
        on_done(result.err({ kind = "cancelled" }))
      end
    end)
  end

  function app.show_basket()
    ports.show_basket(held)
  end

  function app.drop(index)
    local r = basket.drop(held, index)
    if not r.ok then
      return notify_err(r.error)
    end
    held = r.value
    notify_info(("basket: %d"):format(basket.size(held)))
  end

  function app.clear()
    held = basket.empty()
    notify_info("basket cleared")
  end

  function app.basket()
    return held
  end

  ---Pin a target for this tab from every live session, matching ones first.
  function app.pick_target()
    local probe = ports.probe(config)
    local ranking = discover.rank(probe)
    local all = discover.all(ranking)
    if #all == 0 then
      return notify_err({ kind = "no_target", cwd = probe.cwd, hint = ranking.hint })
    end
    ports.pick_target(all, "Pin target for this tab", function(target)
      if target then
        pin(target)
        notify_info("pinned " .. target.label)
      end
    end)
  end

  ---For a statusline: "relay 3" while the basket holds items, "" otherwise.
  function app.status()
    local n = basket.size(held)
    return n > 0 and ("relay %d"):format(n) or ""
  end

  return app
end

return M
