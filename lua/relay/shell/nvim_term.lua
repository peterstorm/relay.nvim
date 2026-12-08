-- Delivers to Claude running in one of this Neovim's own :terminal buffers.

local result = require("relay.core.result")

local M = {}

local PASTE_START, PASTE_END = "\27[200~", "\27[201~"

---chansend that reports whether the terminal took the bytes: 0 written, or a closed
---channel that throws, both mean it did not.
---@param chan integer
---@param data string
---@return boolean
local function send(chan, data)
  local ok, written = pcall(vim.fn.chansend, chan, data)
  return ok and written ~= 0
end

---@param target relay.Target nvim-term target
---@param p relay.Payload
---@param text string the rendered payload
---@param config { submit_delay_ms: integer }
---@param cb fun(r: relay.Result)
function M.deliver(target, p, text, config, cb)
  local alive = vim.api.nvim_buf_is_valid(target.bufnr) and pcall(vim.fn.jobpid, target.chan)
  if not alive then
    return cb(result.err({ kind = "target_gone", label = target.label }))
  end
  -- Bracketed paste: the TUI takes the whole message as one paste, newlines included.
  if not send(target.chan, PASTE_START .. text .. PASTE_END) then
    return cb(result.err({ kind = "transport_failed", message = "the terminal took no input" }))
  end
  if p.delivery == "draft" then
    return cb(result.ok(nil))
  end
  vim.defer_fn(function()
    if send(target.chan, "\r") then
      return cb(result.ok(nil))
    end
    -- The paste landed but Enter did not: the draft sits unsent in the terminal.
    cb(result.err({ kind = "transport_failed", message = "pasted, but the terminal closed before Enter; the draft was not submitted" }))
  end, config.submit_delay_ms)
end

return M
