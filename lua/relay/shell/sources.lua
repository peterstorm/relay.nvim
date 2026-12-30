-- Sources: how other plugins say what their buffers send. A review plugin's buffer shows a
-- commit's file under a name no agent can open; its source answers with what the agent should
-- get instead. Every way of sending a selection (keys, commands, the Lua API) asks here first.

local item = require("relay.core.item")
local result = require("relay.core.result")
local snapshot = require("relay.shell.snapshot")

---Answers for the buffers its plugin owns, with the selection as it is now: the item to send,
---or nil and why it cannot be sent. Plain nil: not this plugin's buffer.
---@alias relay.Source fun(snap: relay.Snapshot): relay.Item?, string?

local M = {}

---@type { name: string, ask: relay.Source }[] in the order they were first set
local sources = {}

---Set the source called `name`, in place of an earlier one; nil removes it.
---@param name string
---@param source relay.Source?
function M.set(name, source)
  assert(type(name) == "string" and name ~= "", "a source needs its plugin's name")
  assert(source == nil or type(source) == "function", "a source is a function")
  for i, s in ipairs(sources) do
    if s.name == name then
      if source then
        s.ask = source
      else
        table.remove(sources, i)
      end
      return
    end
  end
  if source then
    sources[#sources + 1] = { name = name, ask = source }
  end
end

---@return string[]
function M.names()
  return vim.tbl_map(function(s)
    return s.name
  end, sources)
end

---@param name string
---@param why any
---@return relay.Result
local function failed(name, why)
  return result.err({ kind = "source_failed", source = name, message = (tostring(why):gsub("%s*\n%s*", " ")) })
end

---What the first source that knows the buffer sends for `snap`. A source that fails sends
---nothing: relay's own item would leave out what the plugin had to say.
---@param snap relay.Snapshot
---@return relay.Result? Item; nil when no source knows the buffer
function M.item_of(snap)
  for _, s in ipairs(sources) do
    local ran, raw, why = pcall(s.ask, snap)
    if not ran then
      return failed(s.name, raw)
    elseif raw ~= nil then
      local it = item.parse(raw, snapshot.cwd())
      return it.ok and it or failed(s.name, result.describe(it.error))
    elseif why ~= nil then
      return failed(s.name, why)
    end
  end
  return nil
end

return M
