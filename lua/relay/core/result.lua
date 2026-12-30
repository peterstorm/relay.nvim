---@alias relay.Result { ok: true, value: any } | { ok: false, error: relay.Error }

---The closed set of everything that can go wrong; `describe` has one line for each kind.
---@alias relay.Error
---| { kind: "no_target", cwd: string, hint: string? } hint: why a source could not be read
---| { kind: "empty_selection" }
---| { kind: "empty_basket" }
---| { kind: "nothing_to_send" } a send with no items, from any caller
---| { kind: "bad_item", message: string } another plugin's item is not a relay.Item
---| { kind: "source_failed", source: string, message: string } a plugin's source has nothing to send for its buffer
---| { kind: "out_of_range", index: integer, size: integer }
---| { kind: "target_gone", label: string }
---| { kind: "transport_failed", message: string } the message did not arrive
---| { kind: "unconfirmed", label: string, timeout_ms: integer } sent, never acknowledged
---| { kind: "rejected", message: string }
---| { kind: "cancelled" } the person dismissed the target picker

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
    local hint = e.hint and (" (" .. e.hint .. ")") or ""
    return ("no Claude or Pi session for %s%s — start one, or pick any session with :RelayTarget"):format(e.cwd, hint)
  elseif k == "empty_selection" then
    return "nothing selected"
  elseif k == "empty_basket" then
    return "the basket is empty"
  elseif k == "nothing_to_send" then
    return "nothing to send"
  elseif k == "bad_item" then
    return "not an item relay can send: " .. e.message
  elseif k == "source_failed" then
    return ("nothing sent, %s: %s"):format(e.source, e.message)
  elseif k == "out_of_range" then
    return ("no basket item %d (the basket holds %d)"):format(e.index, e.size)
  elseif k == "target_gone" then
    return ("%s is no longer running there; pick again with :RelayTarget"):format(e.label)
  elseif k == "transport_failed" then
    return "delivery failed: " .. e.message
  elseif k == "unconfirmed" then
    return ("%s did not confirm within %d ms; it may still have arrived, so check before sending again"):format(e.label, e.timeout_ms)
  elseif k == "rejected" then
    return "the session refused it: " .. e.message
  elseif k == "cancelled" then
    return "cancelled"
  end
  error("unreachable error kind: " .. tostring(k))
end

---The person's own choice rather than a fault: nothing to report.
---@param e relay.Error
---@return boolean
function M.is_quiet(e)
  return e.kind == "cancelled"
end

return M
