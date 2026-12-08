---@alias relay.Result { ok: true, value: any } | { ok: false, error: relay.Error }

---@alias relay.Error
---| { kind: "no_target", cwd: string }
---| { kind: "empty_selection" }
---| { kind: "empty_basket" }
---| { kind: "out_of_range", index: integer, size: integer }
---| { kind: "target_gone", label: string }
---| { kind: "transport_failed", message: string }
---| { kind: "rejected", message: string }
---| { kind: "cancelled" }

local M = {}

---@return relay.Result
function M.ok(value)
  return { ok = true, value = value }
end

---@param error relay.Error
---@return relay.Result
function M.err(error)
  return { ok = false, error = error }
end

---One line a person can read, for every error kind.
---@param e relay.Error
---@return string
function M.describe(e)
  local k = e.kind
  if k == "no_target" then
    return ("no Claude or Pi session for %s — start one, or pick any session with :RelayTarget"):format(e.cwd)
  elseif k == "empty_selection" then
    return "nothing selected"
  elseif k == "empty_basket" then
    return "the basket is empty"
  elseif k == "out_of_range" then
    return ("no basket item %d (the basket holds %d)"):format(e.index, e.size)
  elseif k == "target_gone" then
    return ("%s is no longer running there; pick again with :RelayTarget"):format(e.label)
  elseif k == "transport_failed" then
    return "delivery failed: " .. e.message
  elseif k == "rejected" then
    return "the session refused it: " .. e.message
  elseif k == "cancelled" then
    return "cancelled"
  end
  error("unreachable error kind: " .. tostring(k))
end

return M
