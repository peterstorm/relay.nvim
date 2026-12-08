-- The Pi socket protocol, v1 (docs/protocol.md): building a request, parsing a response.

local result = require("relay.core.result")

local M = {}

M.VERSION = 1
M.MAX_BYTES = 1024 * 1024

---@class relay.Request
---@field v 1
---@field id string
---@field delivery relay.Delivery
---@field urgency relay.Urgency
---@field text string

---The request as it goes on the wire, without the newline.
---@param request relay.Request
---@return string
function M.encode(request)
  return vim.json.encode(request)
end

---The server caps the encoded line, not the text: escaping and the envelope count too.
---@param id string
---@param payload relay.Payload
---@param text string the rendered payload
---@return relay.Result Request
function M.request(id, payload, text)
  assert(id ~= "", "a request needs an id")
  local request = { v = M.VERSION, id = id, delivery = payload.delivery, urgency = payload.urgency, text = text }
  local size = #M.encode(request)
  if size > M.MAX_BYTES then
    return result.err({ kind = "rejected", message = ("message is %d bytes encoded; the limit is %d"):format(size, M.MAX_BYTES) })
  end
  return result.ok(request)
end

---@param line string one response line, without its newline
---@param id string the request id the response must answer
---@return relay.Result nil on success
function M.parse_response(line, id)
  local ok, decoded = pcall(vim.json.decode, line)
  if not ok or type(decoded) ~= "table" or decoded.v ~= M.VERSION then
    return result.err({ kind = "transport_failed", message = "unreadable response: " .. line:sub(1, 120) })
  end
  if decoded.ok == true and decoded.id == id then
    return result.ok(nil)
  elseif decoded.ok == true then
    return result.err({ kind = "transport_failed", message = "response answers another request" })
  elseif decoded.ok == false and type(decoded.error) == "table" then
    local e = decoded.error
    local kind = type(e.kind) == "string" and e.kind or "unknown"
    local message = type(e.message) == "string" and e.message or ""
    return result.err({ kind = "rejected", message = message ~= "" and (kind .. ": " .. message) or kind })
  end
  return result.err({ kind = "transport_failed", message = "unreadable response: " .. line:sub(1, 120) })
end

return M
