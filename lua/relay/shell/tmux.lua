-- Delivers to Claude in a tmux pane: verify the pane still runs Claude, paste the message as
-- one bracketed paste, and press Enter separately when submitting.

local result = require("relay.core.result")

local M = {}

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

local function failed(step, done)
  local why = vim.trim(done.stderr or "")
  return result.err({ kind = "transport_failed", message = ("tmux %s: %s"):format(step, why ~= "" and why or ("exit " .. done.code)) })
end

---@param target relay.Target tmux target
---@param text string
---@param delivery relay.Delivery
---@param config { tmux: string[], claude_commands: string[], submit_delay_ms: integer }
---@param cb fun(r: relay.Result) called on the main loop
function M.deliver(target, text, delivery, config, cb)
  cb = vim.schedule_wrap(cb)
  local buffer = ("relay-%d"):format(vim.uv.os_getpid())
  run(config.tmux, { "display-message", "-p", "-t", target.pane, "#{pane_current_command}" }, nil, function(probe)
    local command = vim.trim(probe.stdout or "")
    if probe.code ~= 0 or not vim.tbl_contains(config.claude_commands, command) then
      return cb(result.err({ kind = "target_gone", label = target.label }))
    end
    run(config.tmux, { "load-buffer", "-b", buffer, "-" }, text, function(loaded)
      if loaded.code ~= 0 then
        return cb(failed("load-buffer", loaded))
      end
      -- -p: bracketed paste, so newlines in the message do not submit it. -d: delete after.
      run(config.tmux, { "paste-buffer", "-p", "-d", "-b", buffer, "-t", target.pane }, nil, function(pasted)
        if pasted.code ~= 0 then
          return cb(failed("paste-buffer", pasted))
        end
        if delivery == "draft" then
          return cb(result.ok(nil))
        end
        -- The TUI takes the paste in as one event; Enter must arrive after it, not inside it.
        vim.defer_fn(function()
          run(config.tmux, { "send-keys", "-t", target.pane, "Enter" }, nil, function(entered)
            cb(entered.code == 0 and result.ok(nil) or failed("send-keys", entered))
          end)
        end, config.submit_delay_ms)
      end)
    end)
  end)
end

return M
