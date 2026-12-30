-- Delivers to Claude in a tmux pane: verify the pane still runs Claude, paste the message as
-- one bracketed paste, and press Enter separately when submitting. A pane left in a tmux mode
-- (scrolled up in copy mode) is taken out of it first: a mode swallows the Enter, and hides that
-- Claude asked for bracketed pastes, so each line would submit on its own.

local id = require("relay.shell.id")
local result = require("relay.core.result")

local M = {}

---tmux saying the server or the pane does not exist (wording differs across versions), as
---opposed to tmux failing for some other reason.
---@param stderr string?
---@return boolean
function M.says_missing(stderr)
  local s = (stderr or ""):lower()
  return s:find("no server running", 1, true) ~= nil
    or s:find("error connecting to", 1, true) ~= nil
    or s:find("can't find", 1, true) ~= nil
end

---@param tmux string[]
---@param args string[]
---@param stdin string?
---@param cb fun(done: vim.SystemCompleted)
local function run(tmux, args, stdin, cb)
  local cmd = vim.list_extend(vim.list_extend({}, tmux), args)
  local ok, e = pcall(vim.system, cmd, { text = true, stdin = stdin }, cb)
  if not ok then
    cb({ code = -1, signal = 0, stdout = "", stderr = tostring(e) })
  end
end

---Act on a pane with any tmux mode left first, in one tmux call so no key comes between.
---`copy-mode -q` leaves every mode (tmux 3.2), and does nothing on a pane in none.
---@param tmux string[]
---@param pane string
---@param args string[] the tmux command, naming the pane itself
---@param cb fun(done: vim.SystemCompleted)
local function run_on_pane(tmux, pane, args, cb)
  local chained = vim.list_extend({ "copy-mode", "-q", "-t", pane, ";" }, args)
  run(tmux, chained, nil, cb)
end

local function failed(step, done)
  local why = vim.trim(done.stderr or "")
  return result.err({ kind = "transport_failed", message = ("tmux %s: %s"):format(step, why ~= "" and why or ("exit " .. done.code)) })
end

---@param target relay.Target tmux target
---@param p relay.Payload
---@param text string the rendered payload
---@param config { tmux: string[], claude_commands: string[], submit_delay_ms: integer }
---@param cb fun(r: relay.Result) called on the main loop
function M.deliver(target, p, text, config, cb)
  cb = vim.schedule_wrap(cb)
  -- One buffer per delivery, so overlapping sends never paste each other's text.
  local buffer = "relay-" .. id.next()
  run(config.tmux, { "display-message", "-p", "-t", target.pane, "#{pane_current_command}" }, nil, function(probe)
    if probe.code ~= 0 and not M.says_missing(probe.stderr) then
      return cb(failed("display-message", probe))
    end
    local command = vim.trim(probe.stdout or "")
    if probe.code ~= 0 or not vim.list_contains(config.claude_commands, command) then
      return cb(result.err({ kind = "target_gone", label = target.label }))
    end
    run(config.tmux, { "load-buffer", "-b", buffer, "-" }, text, function(loaded)
      if loaded.code ~= 0 then
        return cb(failed("load-buffer", loaded))
      end
      -- -p: bracketed paste, so newlines in the message do not submit it. -d: delete after.
      run_on_pane(config.tmux, target.pane, { "paste-buffer", "-p", "-d", "-b", buffer, "-t", target.pane }, function(pasted)
        if pasted.code ~= 0 then
          return cb(failed("paste-buffer", pasted))
        end
        if p.delivery == "draft" then
          return cb(result.ok(nil))
        end
        -- The TUI takes the paste in as one event; Enter must arrive after it, not inside it.
        vim.defer_fn(function()
          run_on_pane(config.tmux, target.pane, { "send-keys", "-t", target.pane, "Enter" }, function(entered)
            cb(entered.code == 0 and result.ok(nil) or failed("send-keys", entered))
          end)
        end, config.submit_delay_ms)
      end)
    end)
  end)
end

return M
