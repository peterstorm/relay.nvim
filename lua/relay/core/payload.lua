-- A Payload is what one send delivers: a non-empty list of items, an optional question,
-- whether to submit, and how urgently (Pi only).

local result = require("relay.core.result")

---@alias relay.Delivery "draft" | "submit"
---@alias relay.Urgency "followUp" | "steer"

---@class relay.Payload
---@field items relay.Item[] never empty
---@field question string? never blank
---@field delivery relay.Delivery
---@field urgency relay.Urgency

---@class relay.PayloadOptions
---@field question string?
---@field delivery relay.Delivery
---@field urgency relay.Urgency?

local M = {}

local DELIVERIES = { draft = true, submit = true }
local URGENCIES = { followUp = true, steer = true }

---@param items relay.Item[]
---@param opts relay.PayloadOptions
---@return relay.Result Payload
function M.new(items, opts)
  assert(DELIVERIES[opts.delivery], "delivery must be draft or submit")
  local urgency = opts.urgency or "followUp"
  assert(URGENCIES[urgency], "urgency must be followUp or steer")
  if #items == 0 then
    return result.err({ kind = "nothing_to_send" })
  end
  local question = opts.question and vim.trim(opts.question) or nil
  if question == "" then
    question = nil
  end
  return result.ok({
    items = vim.list_extend({}, items),
    question = question,
    delivery = opts.delivery,
    urgency = urgency,
  })
end

return M
