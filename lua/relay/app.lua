-- The orchestrator: capture → item → payload → target → adapter, plus the basket and the
-- tab's pin. Every effect goes through a port, so the policies here (when a pin is cleared,
-- which items leave the basket, what reaches the caller) run against fakes in tests.

local basket = require("relay.core.basket")
local discover = require("relay.core.discover")
local item = require("relay.core.item")
local payload = require("relay.core.payload")
local render = require("relay.core.render")
local reply = require("relay.core.reply")
local result = require("relay.core.result")

local HISTORY = 500 -- replies kept in memory, newest
local VIEW_REPLIES = 50 -- replies shown in a tab's view, newest

---One transport. Every adapter takes the same arguments and answers exactly once.
---@class relay.Adapter
---@field deliver fun(target: relay.Target, p: relay.Payload, text: string, config: relay.Config, cb: fun(r: relay.Result))

---Everything the orchestrator does to the world.
---@class relay.Ports
---@field probe fun(config: relay.Config): relay.Probe
---@field source fun(snap: relay.Snapshot): relay.Result? the Item another plugin sends for its buffer; nil when none knows it
---@field adapters table<string, relay.Adapter> keyed by `target.transport`
---@field pick_target fun(options: relay.Target[], prompt: string, cb: fun(target: relay.Target?), extras: relay.PickExtras)
---@field ask_question fun(presets: string[], allow_none: boolean, cb: fun(answer: relay.Answer))
---@field show_basket fun(b: relay.Basket, actions: relay.BasketActions)
---@field pick_reply fun(replies: relay.Reply[], cb: fun(r: relay.Reply?))
---@field pin { get: fun(): string?, set: fun(key: string?) } the current tab's pinned target key
---@field tabs fun(): { tab: integer, pin: string? }[] every tab, with its pin
---@field tab fun(): integer the current tab
---@field view relay.ViewPort
---@field reply_context fun(key: string): relay.ReplyContext what matching a reply to `key` needs
---@field now fun(): integer milliseconds since the epoch
---@field clock fun(at: integer): string a reply's time, for headings
---@field notify fun(msg: string, level: integer)

---What a picker may show beside each target.
---@class relay.PickExtras
---@field last_reply fun(target: relay.Target): relay.Reply?

---What the basket view can do to the basket.
---@class relay.BasketActions
---@field drop fun(index: integer)
---@field clear fun()
---@field flush fun()

---@class relay.ViewPort
---@field render fun(tab: integer, title: string, lines: string[], sections: relay.ReplySection[])
---@field open fun(tab: integer, focus: boolean)
---@field close fun(tab: integer)
---@field is_open fun(tab: integer): boolean
---@field show_one fun(r: relay.Reply, lines: string[])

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
---@field on_replies fun(list: relay.Reply[]) new replies from the reply source
---@field toggle_replies fun()
---@field reply_history fun()
---@field replies fun(): relay.Reply[] every reply heard, oldest first
---@field stray fun(servername: string): relay.Reply[] terminal replies to this Neovim no tab claims

local M = {}

local function noop() end

---@param config relay.Config
---@param ports relay.Ports
---@param initial relay.Basket? carried over when setup builds a new app
---@return relay.App
function M.new(config, ports, initial)
  local held = initial or basket.empty()
  local app = {}
  ---@type relay.Reply[] oldest first
  local history = {}
  local known = {} ---@type table<string, true> reply names in history
  local labels = {} ---@type table<string, string> target key → label, as last seen
  ---A tab that sent recently opens its view on the first reply that answers it.
  local armed = {} ---@type table<integer, relay.Armed>
  ---What a picker may show beside each target. A wrapper: app.last_reply is defined below.
  local extras = {
    last_reply = function(t)
      return app.last_reply(t)
    end,
  }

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

  ---The replies in `list` that belong to the session pinned as `key`.
  ---@param key string
  ---@param list relay.Reply[]
  ---@param ctx relay.ReplyContext? already looked up for `key`
  ---@return relay.Reply[]
  local function belonging(key, list, ctx)
    ctx = ctx or ports.reply_context(key)
    return vim.tbl_filter(function(r)
      return reply.belongs(r, key, ctx)
    end, list)
  end

  ---@param key string
  ---@return relay.Reply[] oldest first, at most VIEW_REPLIES
  local function replies_for(key)
    local mine = belonging(key, history)
    return vim.list_slice(mine, math.max(1, #mine - VIEW_REPLIES + 1))
  end

  ---Redraw a tab's reply view for the session it is pinned to.
  ---@param tab integer
  ---@param key string?
  local function refresh_view(tab, key)
    if key == nil then
      return ports.view.render(tab, "no session", { "_This tab has no session yet. Send something, or pin one._" }, {})
    end
    local label = labels[key] or key
    local list = replies_for(key)
    if #list == 0 then
      return ports.view.render(tab, label, {
        ("_No replies yet from %s._"):format(label),
        "",
        "_Each answer appears here when its turn finishes._",
      }, {})
    end
    local lines, sections = reply.render(list, ports.clock)
    ports.view.render(tab, label, lines, sections)
  end

  ---@param target relay.Target
  local function pin(target)
    local key = discover.key(target)
    labels[key] = target.label
    local changed = ports.pin.get() ~= key
    ports.pin.set(key)
    local tab = ports.tab()
    if changed and ports.view.is_open(tab) then
      refresh_view(tab, key)
    end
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
      end, extras)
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
      -- The tab and time of the send itself: the person may switch tabs while it is delivered,
      -- and a quick agent may answer before the delivery callback runs.
      local tab, since = ports.tab(), ports.now()
      adapter.deliver(target, p, render.render(p, target.cwd), config, function(r)
        if r.ok then
          notify_info("→ " .. target.label)
          armed[tab] = { key = discover.key(target), since = since }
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
    local r = ports.source(snap) or item.from_snapshot(snap)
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
    ports.show_basket(held, {
      drop = function(index)
        app.drop(index)
        if basket.size(held) > 0 then
          app.show_basket()
        end
      end,
      clear = app.clear,
      flush = function()
        app.flush()
      end,
    })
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
    end, extras)
  end

  ---The newest reply heard from a target, for pickers.
  ---@param target relay.Target
  ---@return relay.Reply?
  function app.last_reply(target)
    local list = replies_for(discover.key(target))
    return list[#list]
  end

  function app.replies()
    return history
  end

  ---Claude replies from a terminal of this Neovim (`nvim` is our servername) that no tab's pin
  ---claims: the terminal is not pinned, or its process tree no longer leads to the hook.
  function app.stray(servername)
    local tabs = ports.tabs()
    return vim.tbl_filter(function(r)
      if r.nvim == nil or r.nvim ~= servername then
        return false
      end
      for _, t in ipairs(tabs) do
        if t.pin and #belonging(t.pin, { r }) > 0 then
          return false
        end
      end
      return true
    end, history)
  end

  ---New replies from the reply source: remember them, update every tab's view they belong
  ---to, and open the view of a tab whose send they answer.
  function app.on_replies(list)
    local fresh = vim.tbl_filter(function(r)
      return not known[r.name]
    end, list)
    if #fresh == 0 then
      return
    end
    for _, r in ipairs(fresh) do
      known[r.name] = true
    end
    history = reply.chronological(vim.list_extend(vim.list_extend({}, history), fresh))
    if #history > HISTORY then
      for i = 1, #history - HISTORY do
        known[history[i].name] = nil
      end
      history = vim.list_slice(history, #history - HISTORY + 1)
    end
    local tabs = ports.tabs()
    local open_tabs = {} ---@type table<integer, true>
    local contexts = {} ---@type table<string, relay.ReplyContext> one lookup per pinned key
    for _, t in ipairs(tabs) do
      open_tabs[t.tab] = true
    end
    for tab in pairs(armed) do
      if not open_tabs[tab] then
        armed[tab] = nil -- the tab closed before its answer came
      end
    end
    for _, t in ipairs(tabs) do
      local key = t.pin
      if key and not contexts[key] then
        contexts[key] = ports.reply_context(key)
      end
      local mine = key and belonging(key, fresh, contexts[key]) or {}
      if #mine > 0 then
        local answers = reply.answers(armed[t.tab], key, mine)
        if answers then
          armed[t.tab] = nil
        end
        if ports.view.is_open(t.tab) then
          refresh_view(t.tab, key)
        elseif answers and config.replies.auto_open then
          refresh_view(t.tab, key)
          ports.view.open(t.tab, false)
        elseif answers then
          notify_info(("%s replied · %sr to read"):format(mine[#mine].agent, config.prefix))
        end
      end
    end
  end

  ---Show or hide this tab's reply view. With no session pinned, find one as a send would.
  function app.toggle_replies()
    local tab = ports.tab()
    if ports.view.is_open(tab) then
      return ports.view.close(tab)
    end
    local key = ports.pin.get()
    if key then
      refresh_view(tab, key)
      return ports.view.open(tab, true)
    end
    with_target(function(target)
      refresh_view(tab, discover.key(target))
      ports.view.open(tab, true)
    end, function(e)
      fail(e, noop)
    end)
  end

  ---Every reply heard, newest first, in a picker; the chosen one opens on its own.
  function app.reply_history()
    if #history == 0 then
      return notify_info("no replies yet")
    end
    ports.pick_reply(vim.iter(history):rev():totable(), function(r)
      if r then
        ports.view.show_one(r, (reply.render({ r }, ports.clock)))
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
