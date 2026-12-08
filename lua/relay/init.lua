-- relay.nvim: ship selections from Neovim into a running Claude Code or Pi session.
-- This module is the shell's orchestrator: capture → item → payload → target → adapter.

local basket = require("relay.core.basket")
local discover = require("relay.core.discover")
local item = require("relay.core.item")
local payload = require("relay.core.payload")
local protocol = require("relay.core.protocol")
local render = require("relay.core.render")
local result = require("relay.core.result")
local snapshot = require("relay.shell.snapshot")

local M = {}

---@class relay.Config
---@field keymaps boolean
---@field prefix string
---@field questions string[] presets offered by ask and flush
---@field claude_commands string[] tmux/process names that mean "Claude is running here"
---@field tmux string[] the tmux command (tests point it at a private server)
---@field submit_delay_ms integer pause between a paste and its Enter
---@field timeout_ms integer how long a Pi session gets to answer
M.defaults = {
  keymaps = true,
  prefix = "<leader>a",
  questions = { "Explain this", "Review this for bugs and design issues", "Quiz me on this" },
  claude_commands = { "claude", ".claude-wrapped" },
  tmux = { "tmux" },
  submit_delay_ms = 120,
  timeout_ms = 3000,
}

---@type relay.Config
local config = vim.deepcopy(M.defaults)

---@type relay.Basket
local held = basket.empty()

local function notify_err(e)
  vim.notify("relay: " .. result.describe(e), vim.log.levels.ERROR)
end

local function notify_info(msg)
  vim.notify("relay: " .. msg, vim.log.levels.INFO)
end

---@param target relay.Target
local function pin(target)
  vim.t.relay_target = discover.key(target)
end

---@param cb fun(target: relay.Target)
local function with_target(cb)
  local probe = require("relay.shell.probe").take(config)
  local ranked, matched = discover.rank(probe)
  local resolution = discover.resolve(vim.t.relay_target, ranked, matched)
  if resolution.kind == "use" then
    pin(resolution.target)
    cb(resolution.target)
  elseif resolution.kind == "pick" then
    require("relay.shell.ui").pick_target(resolution.options, "Send to", function(target)
      if target then
        pin(target)
        cb(target)
      end
    end)
  elseif resolution.kind == "none" then
    notify_err({ kind = "no_target", cwd = probe.cwd })
  end
end

---@param target relay.Target
---@param p relay.Payload
---@param cb fun(r: relay.Result)
local function deliver(target, p, cb)
  local text = render.render(p)
  if target.transport == "tmux" then
    require("relay.shell.tmux").deliver(target, text, p.delivery, config, cb)
  elseif target.transport == "nvim-term" then
    require("relay.shell.nvim_term").deliver(target, text, p.delivery, config, cb)
  elseif target.transport == "pi-socket" then
    local pi_socket = require("relay.shell.pi_socket")
    local request = protocol.request(pi_socket.next_id(), p, text)
    if not request.ok then
      return cb(request)
    end
    pi_socket.deliver(target, request.value, config, cb)
  else
    error("unreachable transport: " .. tostring(target.transport))
  end
end

---Send items to the tab's target. The public entry point other plugins build on.
---@param items relay.Item[]
---@param opts relay.PayloadOptions
---@param on_done fun(r: relay.Result)?
function M.send(items, opts, on_done)
  on_done = on_done or function() end
  local built = payload.new(items, opts)
  if not built.ok then
    notify_err(built.error)
    return on_done(built)
  end
  with_target(function(target)
    deliver(target, built.value, function(r)
      if r.ok then
        notify_info("→ " .. target.label)
      else
        if r.error.kind == "target_gone" and vim.t.relay_target == discover.key(target) then
          vim.t.relay_target = nil
        end
        notify_err(r.error)
      end
      on_done(r)
    end)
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
---@param snap relay.Snapshot
function M.draft(snap)
  local it = item_of(snap)
  if it then
    M.send({ it }, { delivery = "draft" })
  end
end

---Mode 2: ask from Neovim and submit at once.
---@param snap relay.Snapshot
---@param opts { question: string?, urgency: relay.Urgency? }?
function M.ask(snap, opts)
  opts = opts or {}
  local it = item_of(snap)
  if not it then
    return
  end
  local function go(question)
    M.send({ it }, { delivery = "submit", question = question, urgency = opts.urgency })
  end
  if opts.question and vim.trim(opts.question) ~= "" then
    return go(opts.question)
  end
  require("relay.shell.ui").ask_question(config.questions, false, function(answer)
    if answer.kind == "question" then
      go(answer.text)
    end
  end)
end

---Mode 3: collect into the basket.
---@param snap relay.Snapshot
function M.add(snap)
  local it = item_of(snap)
  if not it then
    return
  end
  local before = basket.size(held)
  held = basket.add(held, it)
  notify_info(basket.size(held) == before and ("already in the basket (%d)"):format(before) or ("basket: %d"):format(basket.size(held)))
end

---Mode 3: send the basket as one message. Items are removed only once delivered.
---@param question string?
function M.flush(question)
  local sending = vim.deepcopy(held.items)
  if #sending == 0 then
    return notify_err({ kind = "empty_basket" })
  end
  local function go(q)
    M.send(sending, { delivery = "submit", question = q }, function(r)
      if r.ok then
        held = basket.without(held, sending)
      end
    end)
  end
  if question and vim.trim(question) ~= "" then
    return go(question)
  end
  require("relay.shell.ui").ask_question(config.questions, true, function(answer)
    if answer.kind == "question" then
      go(answer.text)
    elseif answer.kind == "none" then
      go(nil)
    end
  end)
end

function M.show_basket()
  require("relay.shell.ui").show_basket(held)
end

---@param index integer
function M.drop(index)
  local r = basket.drop(held, index)
  if not r.ok then
    return notify_err(r.error)
  end
  held = r.value
  notify_info(("basket: %d"):format(basket.size(held)))
end

function M.clear()
  held = basket.empty()
  notify_info("basket cleared")
end

---@return relay.Basket
function M.basket()
  return held
end

---Pin a target for this tab from every live session, matching ones first.
function M.pick_target()
  local ranked = discover.rank(require("relay.shell.probe").take(config))
  if #ranked == 0 then
    return notify_err({ kind = "no_target", cwd = snapshot.real(vim.fn.getcwd()) })
  end
  require("relay.shell.ui").pick_target(ranked, "Pin target for this tab", function(target)
    if target then
      pin(target)
      notify_info("pinned " .. target.label)
    end
  end)
end

---For a statusline: "relay 3" while the basket holds items, "" otherwise.
---@return string
function M.status()
  local n = basket.size(held)
  return n > 0 and ("relay %d"):format(n) or ""
end

---@param cmd table nvim_create_user_command callback argument
---@return relay.Snapshot
local function snapshot_of(cmd)
  local buf = vim.api.nvim_get_current_buf()
  if cmd.range == 0 then
    return snapshot.whole(buf, cmd.bang)
  end
  return snapshot.lines(buf, cmd.line1, cmd.line2, cmd.bang)
end

local function commands()
  local function cmd(name, fn, opts)
    vim.api.nvim_create_user_command(name, fn, opts)
  end
  local ranged = { range = true, bang = true }
  cmd("RelaySend", function(c)
    M.draft(snapshot_of(c))
  end, vim.tbl_extend("force", ranged, { desc = "relay: fill the agent's input with the selection" }))
  cmd("RelayAsk", function(c)
    M.ask(snapshot_of(c), { question = c.args })
  end, vim.tbl_extend("force", ranged, { nargs = "*", desc = "relay: ask about the selection and submit" }))
  cmd("RelaySteer", function(c)
    M.ask(snapshot_of(c), { question = c.args, urgency = "steer" })
  end, vim.tbl_extend("force", ranged, { nargs = "*", desc = "relay: ask, interrupting a busy Pi turn" }))
  cmd("RelayAdd", function(c)
    M.add(snapshot_of(c))
  end, vim.tbl_extend("force", ranged, { desc = "relay: add the selection to the basket" }))
  cmd("RelayFlush", function(c)
    M.flush(c.args)
  end, { nargs = "*", desc = "relay: send the basket as one message" })
  cmd("RelayBasket", M.show_basket, { desc = "relay: show the basket in quickfix" })
  cmd("RelayBasketDrop", function(c)
    M.drop(tonumber(c.args) or -1)
  end, { nargs = 1, desc = "relay: drop basket item N" })
  cmd("RelayBasketClear", M.clear, { desc = "relay: empty the basket" })
  cmd("RelayTarget", M.pick_target, { desc = "relay: pin a session for this tab" })
end

---Run fn on the live selection (x) or the whole buffer (n), then leave Visual mode.
---@param fn fun(snap: relay.Snapshot)
---@param force_text boolean
---@return fun(), fun()
local function on_selection(fn, force_text)
  local visual = function()
    local snap = snapshot.visual(0, force_text)
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
    fn(snap)
  end
  local normal = function()
    fn(snapshot.whole(0, force_text))
  end
  return visual, normal
end

local function keymaps()
  local p = config.prefix
  local function both(suffix, fn, force_text, desc)
    local visual, normal = on_selection(fn, force_text)
    vim.keymap.set("x", p .. suffix, visual, { desc = "relay: " .. desc .. " (selection)" })
    vim.keymap.set("n", p .. suffix, normal, { desc = "relay: " .. desc .. " (buffer)" })
  end
  both("s", M.draft, false, "draft")
  both("S", M.draft, true, "draft as text")
  both("a", M.ask, false, "ask")
  both("A", M.ask, true, "ask with text")
  both("b", M.add, false, "add to basket")
  vim.keymap.set("n", p .. "B", function()
    M.flush()
  end, { desc = "relay: send the basket" })
  vim.keymap.set("n", p .. "l", M.show_basket, { desc = "relay: show the basket" })
  vim.keymap.set("n", p .. "t", M.pick_target, { desc = "relay: pin a session for this tab" })
end

---@param opts relay.Config?
function M.setup(opts)
  config = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  commands()
  if config.keymaps then
    keymaps()
  end
end

return M
