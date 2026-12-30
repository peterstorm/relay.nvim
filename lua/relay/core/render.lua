-- Payload → the message an agent reads. Agent-neutral: both Claude and Pi read plain text.

local item = require("relay.core.item")

local M = {}

---A code fence one backtick longer than any backtick run in the text (at least three),
---so content that itself contains fences cannot close the block early.
---@param text string
---@return string
function M.fence(text)
  local longest = 0
  for run in text:gmatch("`+") do
    longest = math.max(longest, #run)
  end
  return string.rep("`", math.max(3, longest + 1))
end

---What goes under an item's location: its note, and a text's block (the agent reads a ref's
---file itself).
---@param it relay.Item
---@return string? nil when the location says it all
local function body_of(it)
  if it.kind == "ref" then
    return it.note
  elseif it.kind == "text" then
    local text = it.text:gsub("\n+$", "")
    local fence = M.fence(text)
    local block = table.concat({ fence .. it.lang, text, fence }, "\n")
    return it.note and (it.note .. "\n" .. block) or block
  end
  error("unreachable item kind: " .. tostring(it.kind))
end

---@param payload relay.Payload
---@param cwd string? the agent's directory, which its relative paths start from; nil when
---unknown, and every file goes by its absolute path
---@return string
function M.render(payload, cwd)
  local numbered = #payload.items > 1
  local parts = {}
  local prev_block = nil
  for i, it in ipairs(payload.items) do
    local header, body = item.location(it, cwd), body_of(it)
    local this_block = body ~= nil
    if prev_block ~= nil then
      -- Bare locations stack line by line; an item with more under it needs air around it.
      parts[#parts + 1] = (prev_block or this_block) and "\n\n" or "\n"
    end
    if numbered then
      header = ("%d. %s"):format(i, header)
    end
    parts[#parts + 1] = body and (header .. "\n" .. body) or header
    prev_block = this_block
  end
  local list = table.concat(parts)
  local message = payload.question and (payload.question .. "\n\n" .. list) or list
  -- A draft leaves the cursor on a fresh line for the question.
  return payload.delivery == "draft" and (message .. "\n") or message
end

return M
