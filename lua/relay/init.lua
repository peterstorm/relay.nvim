-- relay.nvim: ship selections from Neovim into a running Claude Code or Pi session.
-- This module is the plugin's face: configuration, commands and keymaps, and the real ports
-- (probe, adapters, UI, the tab's pin) wired into the orchestrator in relay.app.

local App = require("relay.app")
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

---@return relay.Ports
local function real_ports()
  local ui = require("relay.shell.ui")
  return {
    probe = function(config)
      return require("relay.shell.probe").take(config)
    end,
    adapters = {
      ["tmux"] = require("relay.shell.tmux"),
      ["nvim-term"] = require("relay.shell.nvim_term"),
      ["pi-socket"] = require("relay.shell.pi_socket"),
    },
    pick_target = ui.pick_target,
    ask_question = ui.ask_question,
    show_basket = ui.show_basket,
    pin = {
      get = function()
        return vim.t.relay_target
      end,
      set = function(key)
        vim.t.relay_target = key
      end,
    },
    notify = vim.notify,
  }
end

---@type relay.App
local app = App.new(vim.deepcopy(M.defaults), real_ports())

---Send items to the tab's target. The public entry point other plugins build on:
---`on_done` is called exactly once, with ok or the error (cancelled when the picker was dismissed).
---@param items relay.Item[]
---@param opts relay.PayloadOptions
---@param on_done fun(r: relay.Result)?
function M.send(items, opts, on_done)
  app.send(items, opts, on_done)
end

---Mode 1: fill the agent's input; you finish the question there.
---@param snap relay.Snapshot
function M.draft(snap)
  app.draft(snap)
end

---Mode 2: ask from Neovim and submit at once.
---@param snap relay.Snapshot
---@param opts { question: string?, urgency: relay.Urgency? }?
function M.ask(snap, opts)
  app.ask(snap, opts)
end

---Mode 3: collect into the basket.
---@param snap relay.Snapshot
function M.add(snap)
  app.add(snap)
end

---Mode 3: send the basket as one message. Sent items leave it only once delivered.
---@param question string?
---@param on_done fun(r: relay.Result)?
function M.flush(question, on_done)
  app.flush(question, on_done)
end

function M.show_basket()
  app.show_basket()
end

---@param index integer
function M.drop(index)
  app.drop(index)
end

function M.clear()
  app.clear()
end

---@return relay.Basket
function M.basket()
  return app.basket()
end

---Pin a target for this tab from every live session, matching ones first.
function M.pick_target()
  app.pick_target()
end

---For a statusline: "relay 3" while the basket holds items, "" otherwise.
---@return string
function M.status()
  return app.status()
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

---@param prefix string
local function keymaps(prefix)
  local function both(suffix, fn, force_text, desc)
    local visual, normal = on_selection(fn, force_text)
    vim.keymap.set("x", prefix .. suffix, visual, { desc = "relay: " .. desc .. " (selection)" })
    vim.keymap.set("n", prefix .. suffix, normal, { desc = "relay: " .. desc .. " (buffer)" })
  end
  both("s", M.draft, false, "draft")
  both("S", M.draft, true, "draft as text")
  both("a", M.ask, false, "ask")
  both("A", M.ask, true, "ask with text")
  both("b", M.add, false, "add to basket")
  vim.keymap.set("n", prefix .. "B", function()
    M.flush()
  end, { desc = "relay: send the basket" })
  vim.keymap.set("n", prefix .. "l", M.show_basket, { desc = "relay: show the basket" })
  vim.keymap.set("n", prefix .. "t", M.pick_target, { desc = "relay: pin a session for this tab" })
end

---@param opts relay.Config?
function M.setup(opts)
  local config = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  app = App.new(config, real_ports(), app.basket())
  commands()
  if config.keymaps then
    keymaps(config.prefix)
  end
end

return M
