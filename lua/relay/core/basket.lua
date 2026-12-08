-- The Basket: items collected for one later payload. Every operation returns a new basket.

local item = require("relay.core.item")
local result = require("relay.core.result")

---@class relay.Basket
---@field items relay.Item[]

local M = {}

---@return relay.Basket
function M.empty()
  return { items = {} }
end

---@param items relay.Item[]
---@param it relay.Item
---@return boolean
local function holds(items, it)
  return vim.iter(items):any(function(held)
    return item.equal(held, it)
  end)
end

---Adding an item the basket already holds changes nothing (idempotent).
---@param basket relay.Basket
---@param it relay.Item
---@return relay.Basket
function M.add(basket, it)
  if holds(basket.items, it) then
    return basket
  end
  local items = vim.list_extend({}, basket.items)
  items[#items + 1] = it
  return { items = items }
end

---@param basket relay.Basket
---@param index integer 1-based
---@return relay.Result Basket
function M.drop(basket, index)
  local size = #basket.items
  if index < 1 or index > size then
    return result.err({ kind = "out_of_range", index = index, size = size })
  end
  local items = {}
  for i, held in ipairs(basket.items) do
    if i ~= index then
      items[#items + 1] = held
    end
  end
  return result.ok({ items = items })
end

---The basket without the given items — what remains after those items were sent, keeping
---anything added while the send was in flight.
---@param basket relay.Basket
---@param sent relay.Item[]
---@return relay.Basket
function M.without(basket, sent)
  local items = vim.tbl_filter(function(held)
    return not holds(sent, held)
  end, basket.items)
  return { items = items }
end

---@param basket relay.Basket
---@return integer
function M.size(basket)
  return #basket.items
end

return M
