-- An Item is one thing sent to an agent: a ref the agent reads itself, or the text inline.
-- `from_snapshot` holds the ref-or-text rule; it is pure over a Snapshot.

local result = require("relay.core.result")

---@class relay.Range
---@field first integer 1-based, first <= last
---@field last integer

---@alias relay.Item
---| { kind: "ref", path: string, range: relay.Range? }
---| { kind: "text", origin: string, range: relay.Range?, lang: string, text: string }

---What the shell reads from a buffer. Plain data; no handles.
---@class relay.Snapshot
---@field cwd string absolute, no trailing slash
---@field path string? absolute file name of the buffer, nil when unnamed
---@field buftype string '' for a normal file buffer
---@field filetype string
---@field modified boolean unsaved changes
---@field on_disk boolean the path is a readable regular file
---@field range relay.Range? nil = the whole buffer
---@field text string the selected text, exact (charwise selections honoured)
---@field partial boolean the selection cuts through lines, so a line range would lose it
---@field force_text boolean

local M = {}

---@param a integer
---@param b integer
---@return relay.Range
function M.range(a, b)
  local function line(n)
    return type(n) == "number" and n >= 1 and n == math.floor(n)
  end
  assert(line(a) and line(b), "range needs positive integer line numbers")
  if a > b then
    a, b = b, a
  end
  return { first = a, last = b }
end

---A path as the agent should read it: relative when it is under cwd.
---@param path string
---@param cwd string
---@return string
function M.display_path(path, cwd)
  if path == cwd then
    return "."
  end
  local prefix = cwd == "/" and "/" or cwd .. "/"
  if path:sub(1, #prefix) == prefix then
    return path:sub(#prefix + 1)
  end
  return path
end

local function basename(path)
  return path:match("([^/]+)/*$") or path
end

---@param s relay.Snapshot
---@return string
local function origin_of(s)
  if s.buftype == "help" and s.path then
    return "help:" .. basename(s.path)
  elseif s.buftype == "terminal" then
    return "terminal"
  elseif s.path and s.path:match("^relay://replies/") then
    return "your earlier answer" -- a follow-up quoting the reply view, sent to the same session
  elseif s.path == nil or s.path == "" then
    return "[No Name]"
  end
  local shown = M.display_path(s.path, s.cwd)
  return s.modified and (shown .. " (unsaved)") or shown
end

---A ref says only `path:first-last`, so it is honest only for whole saved lines.
---@param s relay.Snapshot
---@return boolean
local function is_referable(s)
  return not s.force_text and not s.partial and s.buftype == "" and s.path ~= nil and s.on_disk and not s.modified
end

---@param s relay.Snapshot
---@return relay.Result Item
function M.from_snapshot(s)
  if is_referable(s) then
    return result.ok({ kind = "ref", path = M.display_path(s.path, s.cwd), range = s.range })
  end
  if not s.text:find("%S") then
    return result.err({ kind = "empty_selection" })
  end
  return result.ok({ kind = "text", origin = origin_of(s), range = s.range, lang = s.filetype, text = s.text })
end

---Structural equality, so a basket can refuse duplicates.
---@param a relay.Item
---@param b relay.Item
---@return boolean
function M.equal(a, b)
  return vim.deep_equal(a, b)
end

return M
