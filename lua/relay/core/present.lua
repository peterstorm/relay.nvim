-- What pickers show: one-line labels and preview text for targets, basket items and
-- replies. Pure, and shared by the Telescope and native pickers.

local reply = require("relay.core.reply")

local M = {}

---@param path string
---@param home string?
---@return string
local function tilde(path, home)
  if home and home ~= "" and (path == home or path:sub(1, #home + 1) == home .. "/") then
    return "~" .. path:sub(#home + 1)
  end
  return path
end

---@param it relay.Item
---@return string
local function where(it)
  local range = it.range and (it.range.first == it.range.last and (":" .. it.range.first) or (":%d-%d"):format(it.range.first, it.range.last)) or ""
  return (it.kind == "ref" and it.path or it.origin) .. range
end

---One basket line: `[2] src/a.lua:3-9` for a reference, `[3] scratch · lua · first line` for text.
---@param index integer
---@param it relay.Item
---@param home string?
---@return string
function M.basket_line(index, it, home)
  if it.kind == "ref" then
    return ("[%d] %s"):format(index, tilde(where(it), home))
  end
  local first = vim.trim(it.text):match("^[^\n]*")
  return ("[%d] %s · %s · %s"):format(index, tilde(where(it), home), it.lang ~= "" and it.lang or "text", first)
end

---One reply line for a list: time, agent, where, and what was asked.
---@param r relay.Reply
---@param clock fun(at: integer): string
---@param home string?
---@return string
function M.reply_line(r, clock, home)
  return ("%s  %-6s  %s  %s"):format(clock(r.at), r.agent, tilde(r.cwd, home), reply.headline(r))
end

---The heading of a target's preview: what it is, and the start of its last answer.
---@param target relay.Target
---@param last relay.Reply?
---@param clock fun(at: integer): string
---@return string[]
function M.target_preview(target, last, clock)
  local lines = { "# " .. target.label, "" }
  local facts = {
    { "transport", target.transport },
    { "cwd", target.cwd or "unknown" },
    { "pane", target.pane },
    { "pid", target.pid and tostring(target.pid) or nil },
  }
  for _, f in ipairs(facts) do
    if f[2] then
      lines[#lines + 1] = ("- **%s**: `%s`"):format(f[1], f[2])
    end
  end
  if last then
    vim.list_extend(lines, { "", ("## last reply · %s"):format(clock(last.at)), "" })
    vim.list_extend(lines, vim.split(vim.trim(last.text), "\n", { plain = true }))
  end
  return lines
end

---Up to `n` lines from the end of a screen capture, without the blank lines below the
---prompt that a terminal pads with.
---@param lines string[]
---@param n integer
---@return string[]
function M.screen_tail(lines, n)
  local last = #lines
  while last > 0 and vim.trim(lines[last]) == "" do
    last = last - 1
  end
  return vim.list_slice(lines, math.max(1, last - n + 1), last)
end

return M
