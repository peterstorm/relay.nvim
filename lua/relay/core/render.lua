-- Payload → the message an agent reads. Agent-neutral: both Claude and Pi read plain text.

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

---@param range relay.Range?
---@return string
local function lines_suffix(range)
  if range == nil then
    return ""
  elseif range.first == range.last then
    return ":" .. range.first
  end
  return (":%d-%d"):format(range.first, range.last)
end

---@param item relay.Item
---@return string header, string? body
local function render_item(item)
  if item.kind == "ref" then
    return item.path .. lines_suffix(item.range), nil
  elseif item.kind == "text" then
    local text = item.text:gsub("\n+$", "")
    local fence = M.fence(text)
    return item.origin .. lines_suffix(item.range), table.concat({ fence .. item.lang, text, fence }, "\n")
  end
  error("unreachable item kind: " .. tostring(item.kind))
end

---@param payload relay.Payload
---@return string
function M.render(payload)
  local numbered = #payload.items > 1
  local blocks = {}
  for i, item in ipairs(payload.items) do
    local header, body = render_item(item)
    if numbered then
      header = ("%d. %s"):format(i, header)
    end
    blocks[#blocks + 1] = body and (header .. "\n" .. body) or header
  end
  -- Refs stack line by line; a text block needs air around it.
  local parts = {}
  for i, block in ipairs(blocks) do
    if i > 1 then
      local prev_text, this_text = payload.items[i - 1].kind == "text", payload.items[i].kind == "text"
      parts[#parts + 1] = (prev_text or this_text) and "\n\n" or "\n"
    end
    parts[#parts + 1] = block
  end
  local items = table.concat(parts)
  local message = payload.question and (payload.question .. "\n\n" .. items) or items
  -- A draft leaves the cursor on a fresh line for the question.
  return payload.delivery == "draft" and (message .. "\n") or message
end

return M
