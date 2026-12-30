-- An Item is one thing sent to an agent: a ref the agent reads itself, or the text inline.
-- `from_snapshot` holds the ref-or-text rule; it is pure over a Snapshot. Files keep their
-- absolute path: what a file is called depends on who reads it, so `location` names it for a
-- reader's directory (the agent's in a message, Neovim's in a list).

local result = require("relay.core.result")

---@class relay.Range
---@field first integer 1-based, first <= last
---@field last integer

---Where a file's text comes from.
---@class relay.FileOrigin
---@field path string absolute
---@field unsaved boolean the buffer has edits the file lacks

---`note` is one line about the item, sent under its location: what a plugin knows about the
---lines that neither the file nor the text says.
---@alias relay.Item
---| { kind: "ref", path: string, range: relay.Range?, note: string? } path: absolute
---| { kind: "text", origin: string|relay.FileOrigin, range: relay.Range?, lang: string, text: string, note: string? }

---What the shell reads from a buffer. Plain data.
---@class relay.Snapshot
---@field buf integer the buffer read, for a source (relay.set_source) to recognise
---@field path string? absolute file name of the buffer, or the name another plugin gave it; nil when unnamed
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

---@param path string
---@return boolean
local function is_absolute(path)
  return path:sub(1, 1) == "/"
end

---A path as a reader in `cwd` should see it: relative when it is under cwd, as it is when it is
---not or when the reader's directory is unknown.
---@param path string
---@param cwd string?
---@return string
function M.display_path(path, cwd)
  if cwd == nil then
    return path
  elseif path == cwd then
    return "."
  end
  local prefix = cwd == "/" and "/" or cwd .. "/"
  if path:sub(1, #prefix) == prefix then
    return path:sub(#prefix + 1)
  end
  return path
end

---Where an item comes from, for a reader in `cwd`: `src/a.lua:3-9`, `src/a.lua:3`, or a text
---item's origin with its lines.
---@param it relay.Item
---@param cwd string? nil when the reader's directory is unknown
---@return string
function M.location(it, cwd)
  local name
  if it.kind == "ref" then
    name = M.display_path(it.path, cwd)
  elseif type(it.origin) == "string" then
    name = it.origin
  else
    name = M.display_path(it.origin.path, cwd) .. (it.origin.unsaved and " (unsaved)" or "")
  end
  local r = it.range
  if r == nil then
    return name
  elseif r.first == r.last then
    return ("%s:%d"):format(name, r.first)
  end
  return ("%s:%d-%d"):format(name, r.first, r.last)
end

---@param path string
---@param cwd string
---@return string
local function anchored(path, cwd)
  return is_absolute(path) and path or vim.fs.normalize(vim.fs.joinpath(cwd, path), { expand_env = false })
end

---@param v any
---@return boolean
local function is_line_of_text(v)
  return type(v) == "string" and v:find("%S") ~= nil and not v:find("[\r\n]")
end

---@param raw any
---@param cwd string
---@return relay.Item? item
---@return string? why what is wrong with `raw`
local function parsed(raw, cwd)
  if type(raw) ~= "table" then
    return nil, "an item is a table"
  end
  local range, note = raw.range, raw.note
  if range ~= nil then
    local ok, ordered = pcall(function()
      return M.range(range.first, range.last)
    end)
    if not ok then
      return nil, "range is { first = line, last = line }"
    end
    range = ordered
  end
  if note ~= nil and not is_line_of_text(note) then
    return nil, "note is one line of text"
  end
  if raw.kind == "ref" then
    if not is_line_of_text(raw.path) then
      return nil, "a ref's path is a file name"
    end
    return { kind = "ref", path = anchored(raw.path, cwd), range = range, note = note }
  elseif raw.kind ~= "text" then
    return nil, 'kind is "ref" or "text"'
  end
  local origin = raw.origin
  if type(origin) == "table" and is_line_of_text(origin.path) then
    origin = { path = anchored(origin.path, cwd), unsaved = origin.unsaved == true }
  elseif not is_line_of_text(origin) then
    return nil, "a text's origin is one line of text, or { path = ..., unsaved = ... }"
  end
  if type(raw.lang) ~= "string" or raw.lang:find("%s") then
    return nil, 'a text\'s lang is a filetype, or ""'
  elseif type(raw.text) ~= "string" or not raw.text:find("%S") then
    return nil, "a text's text is not blank"
  end
  return { kind = "text", origin = origin, range = range, lang = raw.lang, text = raw.text, note = note }
end

---An item from outside relay. A relative path is read from `cwd`, the directory its caller
---named it in.
---@param raw any
---@param cwd string
---@return relay.Result Item
function M.parse(raw, cwd)
  local it, why = parsed(raw, cwd)
  if it then
    return result.ok(it)
  end
  return result.err({ kind = "bad_item", message = why })
end

local function basename(path)
  return path:match("([^/]+)/*$") or path
end

---@param s relay.Snapshot
---@return string|relay.FileOrigin a string for anything but a file
local function origin_of(s)
  if s.buftype == "help" and s.path then
    return "help:" .. basename(s.path)
  elseif s.buftype == "terminal" then
    return "terminal"
  elseif s.path and s.path:match("^relay://replies/") then
    return "your earlier answer" -- a follow-up quoting the reply view, sent to the same session
  elseif s.path == nil or s.path == "" then
    return "[No Name]"
  elseif not is_absolute(s.path) then -- another plugin's buffer, by the name it chose
    return s.modified and (s.path .. " (unsaved)") or s.path
  end
  return { path = s.path, unsaved = s.modified }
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
    return result.ok({ kind = "ref", path = s.path, range = s.range })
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
