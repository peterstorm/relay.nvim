-- Delivers to Claude running in one of this Neovim's own :terminal buffers.

local result = require("relay.core.result")

local M = {}

local PASTE_START, PASTE_END = "\27[200~", "\27[201~"

---@param target relay.Target nvim-term target
---@param text string
---@param delivery relay.Delivery
---@param config { submit_delay_ms: integer }
---@param cb fun(r: relay.Result)
function M.deliver(target, text, delivery, config, cb)
  local alive = vim.api.nvim_buf_is_valid(target.bufnr) and pcall(vim.fn.jobpid, target.chan)
  if not alive then
    return cb(result.err({ kind = "target_gone", label = target.label }))
  end
  -- Bracketed paste: the TUI takes the whole message as one paste, newlines included.
  if vim.fn.chansend(target.chan, PASTE_START .. text .. PASTE_END) == 0 then
    return cb(result.err({ kind = "transport_failed", message = "the terminal took no input" }))
  end
  if delivery == "draft" then
    return cb(result.ok(nil))
  end
  vim.defer_fn(function()
    local sent = pcall(vim.fn.chansend, target.chan, "\r")
    cb(sent and result.ok(nil) or result.err({ kind = "target_gone", label = target.label }))
  end, config.submit_delay_ms)
end

return M
