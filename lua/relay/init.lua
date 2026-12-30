-- relay.nvim: ship selections from Neovim into a running Claude Code or Pi session.
-- This module is the plugin's face: configuration, commands and keymaps, and the real ports
-- (probe, adapters, UI, the tab's pin) wired into the orchestrator in relay.app.

local App = require("relay.app")
local item = require("relay.core.item")
local result = require("relay.core.result")
local snapshot = require("relay.shell.snapshot")
local sources = require("relay.shell.sources")

local M = {}

---@class relay.Config
---@field keymaps boolean
---@field prefix string
---@field questions string[] presets offered by ask and flush
---@field claude_commands string[] tmux/process names that mean "Claude is running here"
---@field tmux string[] the tmux command (tests point it at a private server)
---@field submit_delay_ms integer pause between a paste and its Enter
---@field timeout_ms integer how long a Pi session gets to answer
---@field replies relay.RepliesConfig
---@field ui { picker: "auto"|"telescope"|"native" }

---@class relay.RepliesConfig
---@field enabled boolean listen for replies at all
---@field auto_open boolean open the view on the first reply after a send (else notify)
---@field layout "right"|"below"|"float"
---@field width number fraction of the screen for layout = "right"
---@field height number fraction of the screen for layout = "below"
---@field keep_days number replies older than this are deleted when Neovim starts

M.defaults = {
  keymaps = true,
  prefix = "<leader>a",
  questions = { "Explain this", "Review this for bugs and design issues", "Quiz me on this" },
  claude_commands = { "claude", ".claude-wrapped" },
  tmux = { "tmux" },
  submit_delay_ms = 120,
  timeout_ms = 3000,
  replies = { enabled = true, auto_open = true, layout = "right", width = 0.4, height = 0.35, keep_days = 7 },
  ui = { picker = "auto" },
}

---Milliseconds since the epoch.
---@return integer
local function now()
  local sec, usec = vim.uv.gettimeofday()
  return sec * 1000 + math.floor(usec / 1000)
end

---A reply's time: "14:03" today, "Dec 07 14:03" before.
---@param at integer
---@return string
local function clock(at)
  local secs = math.floor(at / 1000)
  return os.date("%Y%m%d", secs) == os.date("%Y%m%d") and os.date("%H:%M", secs) or os.date("%b %d %H:%M", secs)
end

---@type "telescope"|"native"|nil nil until the first picker opens
local picker_backend

---@param config relay.Config
---@return "telescope"|"native"
local function wanted_backend(config)
  local want = config.ui.picker
  if want == "telescope" or (want == "auto" and require("relay.shell.pickers_telescope").available()) then
    return "telescope"
  end
  return "native"
end

---@type relay.Config the config of the live app, for :checkhealth
local live_config = vim.deepcopy(M.defaults)

---The picker ports for `config`. The backend is chosen when the first picker opens, not at
---setup: a lazy-loaded telescope.nvim is loadable by then, and requiring relay never loads it.
---@param config relay.Config
---@return table
local function pickers(config)
  local chosen
  local function backend()
    if chosen then
      return chosen
    end
    if wanted_backend(config) == "telescope" then
      picker_backend, chosen = "telescope", require("relay.shell.pickers_telescope").new(config, clock)
    else
      local native = require("relay.shell.ui")
      picker_backend, chosen = "native", {
        pick_target = native.pick_target,
        ask_question = native.ask_question,
        show_basket = native.show_basket,
        pick_reply = native.pick_reply(clock),
      }
    end
    return chosen
  end
  local function port(name)
    return function(...)
      return backend()[name](...)
    end
  end
  picker_backend = nil
  return {
    pick_target = port("pick_target"),
    ask_question = port("ask_question"),
    show_basket = port("show_basket"),
    pick_reply = port("pick_reply"),
  }
end

---@param config relay.Config
---@return relay.Ports
local function real_ports(config)
  local ui = pickers(config)
  local view = require("relay.shell.reply_view")
  view.configure({ layout = config.replies.layout, width = config.replies.width, height = config.replies.height })
  return {
    probe = function(config)
      return require("relay.shell.probe").take(config)
    end,
    source = sources.item_of,
    adapters = {
      ["tmux"] = require("relay.shell.tmux"),
      ["nvim-term"] = require("relay.shell.nvim_term"),
      ["pi-socket"] = require("relay.shell.pi_socket"),
    },
    pick_target = ui.pick_target,
    ask_question = ui.ask_question,
    show_basket = ui.show_basket,
    pick_reply = ui.pick_reply,
    pin = {
      get = function()
        return vim.t.relay_target
      end,
      set = function(key)
        vim.t.relay_target = key
      end,
    },
    tabs = function()
      return vim.tbl_map(function(tab)
        return { tab = tab, pin = vim.t[tab].relay_target }
      end, vim.api.nvim_list_tabpages())
    end,
    tab = vim.api.nvim_get_current_tabpage,
    view = view,
    reply_context = function(key)
      local k = require("relay.core.discover").parse_key(key)
      local bufnr = k and k.kind == "term" and k.bufnr or nil
      local job = bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.b[bufnr].terminal_job_pid
      return {
        servername = vim.v.servername,
        term_pids = job and require("relay.shell.probe").tree_pids(job) or nil,
      }
    end,
    now = now,
    clock = clock,
    notify = vim.notify,
  }
end

---@type relay.App
local app = App.new(vim.deepcopy(M.defaults), real_ports(M.defaults))

---@type relay.ReplySource?
local source

---Send items to the tab's target. The public entry point other plugins build on:
---`on_done` is called exactly once, with ok or the error (cancelled when the picker was dismissed).
---A relative ref is read from Neovim's current directory; the message names it for the agent's.
---@param items relay.Item[]
---@param opts relay.PayloadOptions
---@param on_done fun(r: relay.Result)?
function M.send(items, opts, on_done)
  local cwd, parsed = snapshot.cwd(), {}
  for i, raw in ipairs(items) do
    local it = item.parse(raw, cwd)
    if not it.ok then
      vim.notify("relay: " .. result.describe(it.error), vim.log.levels.ERROR)
      return on_done and on_done(it)
    end
    parsed[i] = it.value
  end
  app.send(parsed, opts, on_done)
end

---Say what your plugin's buffers send: relay asks `source` whenever a selection or buffer is
---sent or added to the basket, by key, command or Lua. It answers with the item to send, with
---nil and the reason nothing can be sent, or with nil for a buffer that is not your plugin's.
---Setting a name again replaces its source; nil removes it. Works before and after setup().
---@param name string your plugin's, shown in its errors
---@param source relay.Source?
function M.set_source(name, source)
  sources.set(name, source)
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

---Show or hide this tab's reply view.
function M.toggle_replies()
  app.toggle_replies()
end

---Every reply heard, newest first, in a picker.
function M.reply_history()
  app.reply_history()
end

---Every reply heard this session, oldest first.
---@return relay.Reply[]
function M.replies()
  return app.replies()
end

---The reply source's state, for :checkhealth; nil when replies are off.
---@return relay.ReplySourceState?
function M.replies_state()
  return source and source.state() or nil
end

---Claude replies from this Neovim's terminals that no tab's pin claims, for :checkhealth.
---@return relay.Reply[]
function M.stray_replies()
  return app.stray(vim.v.servername)
end

---The picker backend, for :checkhealth: the one in use, else the one the first picker will
---choose, and whether it has been chosen yet.
---@return "telescope"|"native" backend, boolean chosen
function M.picker_backend()
  if picker_backend then
    return picker_backend, true
  end
  return wanted_backend(live_config), false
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
  cmd("RelayReplies", M.toggle_replies, { desc = "relay: show or hide this tab's replies" })
  cmd("RelayReplyHistory", M.reply_history, { desc = "relay: every reply heard, in a picker" })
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
  vim.keymap.set("n", prefix .. "r", M.toggle_replies, { desc = "relay: show or hide replies" })
  vim.keymap.set("n", prefix .. "R", M.reply_history, { desc = "relay: reply history" })
end

---Listen for replies (docs/replies.md) and keep the views in step with tabs and focus.
---@param config relay.Config
local function listen(config)
  local group = vim.api.nvim_create_augroup("relay_replies", { clear = true })
  if source then
    source.stop()
    source = nil
  end
  if not config.replies.enabled then
    return
  end
  source = require("relay.shell.replies").start({
    cwd = vim.fn.getcwd(),
    servername = vim.v.servername ~= "" and vim.v.servername or nil,
    keep_days = config.replies.keep_days,
    now = now,
  }, function(list)
    app.on_replies(list)
  end)
  local err = source.state().error
  if err then
    -- Without a listener file no agent writes replies here, so say why once, now.
    vim.notify("relay: not listening for replies: " .. err .. " (:checkhealth relay)", vim.log.levels.WARN)
  end
  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      source.scan() -- makes up for any watcher event the OS dropped
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      source.stop()
    end,
  })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = group,
    callback = function()
      require("relay.shell.reply_view").forget_closed()
    end,
  })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = group,
    callback = function()
      require("relay.shell.reply_view").open_pending()
    end,
  })
end

---@param opts relay.Config?
function M.setup(opts)
  local config = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  local carried = app.replies()
  live_config = config
  app = App.new(config, real_ports(config), app.basket())
  app.on_replies(carried)
  commands()
  if config.keymaps then
    keymaps(config.prefix)
  end
  listen(config)
end

return M
