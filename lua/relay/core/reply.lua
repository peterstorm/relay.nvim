-- Replies: an agent's finished turn, written as a file by the Pi extension or the Claude hook
-- (docs/replies.md). Parsing, matching a reply to a tab's target, expiry and rendering the
-- reply view are all pure.

---@class relay.Reply
---@field name string the file name; a reply's identity
---@field agent "pi"|"claude"
---@field session string
---@field at integer milliseconds since the epoch
---@field cwd string
---@field text string
---@field prompt string?
---@field socket string? pi only
---@field pane string? $TMUX_PANE of the agent
---@field nvim string? claude only: $NVIM, when it runs in a Neovim terminal
---@field pids integer[]? claude only: the hook's process ancestry
---@field aborted boolean
---@field truncated boolean

---@alias relay.ReplyParse { ok: true, value: relay.Reply } | { ok: false, error: string }

---What a target key needs to recognise a reply that is not in the reply itself.
---@class relay.ReplyContext
---@field servername string? this Neovim's v:servername
---@field term_pids table<integer, true>? pids in the pinned terminal's job tree

local discover = require("relay.core.discover")

local M = {}

M.MAX_TEXT_BYTES = 262144
M.MAX_PROMPT_BYTES = 16384
local MAX_SESSION = 128
local MAX_PIDS = 16
local PROMPT_LINES = 4

local function bad(why)
  return { ok = false, error = why }
end

local function is_abs(s)
  return type(s) == "string" and s:sub(1, 1) == "/"
end

local function is_session(s)
  return type(s) == "string" and #s > 0 and #s <= MAX_SESSION and s:match("^[%w_-]+$") ~= nil
end

local function is_int(n)
  return type(n) == "number" and n == math.floor(n) and n > 0 and n < 2 ^ 53
end

---Milliseconds since the epoch with exactly 13 digits: what a reply file name can carry.
local function is_epoch_ms(n)
  return is_int(n) and n >= 1e12 and n < 1e13
end

local function optional(v, check)
  return v == nil or check(v)
end

local function is_bool(b)
  return type(b) == "boolean"
end

local function is_prompt(p)
  return type(p) == "string" and #p <= M.MAX_PROMPT_BYTES
end

local function is_pane(p)
  return type(p) == "string" and p:match("^%%%d+$") ~= nil
end

local function is_nvim(s)
  return type(s) == "string" and s ~= ""
end

local function is_pids(list)
  if type(list) ~= "table" or #list > MAX_PIDS or next(list) ~= nil and #list == 0 then
    return false
  end
  for _, p in ipairs(list) do
    if not is_int(p) then
      return false
    end
  end
  return true
end

---A decoded reply file (JSON nulls as nil) becomes a Reply, or the reason it is not one.
---@param name string
---@param d any
---@return relay.ReplyParse
function M.parse(name, d)
  if type(d) ~= "table" or vim.islist(d) and #d > 0 then
    return bad("not a JSON object")
  elseif d.v ~= 1 then
    return bad("unsupported version " .. tostring(d.v))
  elseif d.agent ~= "pi" and d.agent ~= "claude" then
    return bad("unknown agent " .. tostring(d.agent))
  elseif not is_session(d.session) then
    return bad("bad session")
  elseif not is_epoch_ms(d.at) then
    return bad("at must be milliseconds since the epoch (13 digits)")
  elseif not is_abs(d.cwd) then
    return bad("cwd must be absolute")
  elseif type(d.text) ~= "string" or vim.trim(d.text) == "" or #d.text > M.MAX_TEXT_BYTES then
    return bad("text must be non-blank and at most " .. M.MAX_TEXT_BYTES .. " bytes")
  elseif not optional(d.prompt, is_prompt) then
    return bad("bad prompt")
  elseif not optional(d.tmuxPane, is_pane) then
    return bad("tmuxPane must be %N")
  elseif not optional(d.aborted, is_bool) or not optional(d.truncated, is_bool) then
    return bad("aborted and truncated must be booleans")
  end
  if d.agent == "pi" then
    if not is_abs(d.socket) then
      return bad("a pi reply needs its socket")
    elseif d.nvim ~= nil or d.pids ~= nil then
      return bad("nvim and pids are claude-only")
    end
  else
    if d.socket ~= nil then
      return bad("socket is pi-only")
    elseif not optional(d.nvim, is_nvim) or not optional(d.pids, is_pids) then
      return bad("bad nvim or pids")
    end
  end
  return {
    ok = true,
    value = {
      name = name,
      agent = d.agent,
      session = d.session,
      at = d.at,
      cwd = d.cwd,
      text = d.text,
      prompt = d.prompt,
      socket = d.socket,
      pane = d.tmuxPane,
      nvim = d.nvim,
      pids = d.pids,
      aborted = d.aborted == true,
      truncated = d.truncated == true,
    },
  }
end

---The session and time a reply file name carries, or nil for anything that is not one.
---@param file string
---@return { session: string, at: integer }?
function M.name_info(file)
  local session, at, nonce = file:match("^([%w_-]+)%.(%d%d%d%d%d%d%d%d%d%d%d%d%d)%.([%l%d]+)%.json$")
  if session == nil or #session > MAX_SESSION or #nonce > 16 then
    return nil
  end
  return { session = session, at = tonumber(at) }
end

---Whether a reply belongs to the tab pinned to `key` (docs/replies.md, "Which tab shows it").
---@param r relay.Reply
---@param key string? a target key from discover.key
---@param ctx relay.ReplyContext
---@return boolean
function M.belongs(r, key, ctx)
  local k = discover.parse_key(key)
  if k == nil then
    return false
  elseif k.kind == "pi" then
    return r.agent == "pi" and r.socket == k.socket
  elseif k.kind == "tmux" then
    return r.agent == "claude" and r.nvim == nil and r.pane == k.pane
  elseif k.kind == "term" then
    if r.agent ~= "claude" or r.nvim == nil or r.nvim ~= ctx.servername or not ctx.term_pids then
      return false
    end
    for _, pid in ipairs(r.pids or {}) do
      if ctx.term_pids[pid] then
        return true
      end
    end
  end
  return false
end

---A tab armed by a send, waiting for that send's answer.
---@class relay.Armed
---@field key string the target the send went to
---@field since integer when the send started, milliseconds

---Whether `mine` (new replies that belong to the tab's pinned `key`) answer the tab's armed
---send: the pin is still the target the send went to, and a reply is from after the send.
---@param armed relay.Armed?
---@param key string
---@param mine relay.Reply[]
---@return boolean
function M.answers(armed, key, mine)
  if armed == nil or armed.key ~= key then
    return false
  end
  for _, r in ipairs(mine) do
    if r.at >= armed.since then
      return true
    end
  end
  return false
end

---@param at integer
---@param now integer milliseconds
---@param keep_days number
---@return boolean
function M.expired(at, now, keep_days)
  return now - at > keep_days * 24 * 60 * 60 * 1000
end

---Oldest first, by time and then name, so the order never depends on arrival.
---@param replies relay.Reply[]
---@return relay.Reply[]
function M.chronological(replies)
  local out = vim.list_extend({}, replies)
  table.sort(out, function(a, b)
    if a.at ~= b.at then
      return a.at < b.at
    end
    return a.name < b.name
  end)
  return out
end

---A reply's prompt, trimmed, or nil when it has none worth showing.
---@param r relay.Reply
---@return string?
local function prompt_of(r)
  local p = r.prompt and vim.trim(r.prompt)
  return p ~= "" and p or nil
end

---The first line of a reply's prompt (else of its answer), for one-line labels.
---@param r relay.Reply
---@return string
function M.headline(r)
  return (prompt_of(r) or vim.trim(r.text)):match("^[^\n]*")
end

---@class relay.ReplySection
---@field first integer 1-based line of the section's heading
---@field last integer its last line
---@field reply relay.Reply

---The reply view's text: one markdown section per reply, oldest first, and where each is.
---@param replies relay.Reply[]
---@param clock fun(at: integer): string formats a reply's time
---@return string[] lines, relay.ReplySection[] sections
function M.render(replies, clock)
  local lines, sections = {}, {}
  for _, r in ipairs(M.chronological(replies)) do
    local first = #lines + 1
    local marks = (r.aborted and " · stopped" or "") .. (r.truncated and " · truncated" or "")
    lines[#lines + 1] = ("## %s · %s%s"):format(r.agent, clock(r.at), marks)
    lines[#lines + 1] = ""
    local asked = prompt_of(r)
    if asked then
      local prompt = vim.split(asked, "\n", { plain = true })
      for i = 1, math.min(#prompt, PROMPT_LINES) do
        lines[#lines + 1] = prompt[i] == "" and ">" or "> " .. prompt[i]
      end
      if #prompt > PROMPT_LINES then
        lines[#lines + 1] = ("> … (%d more lines)"):format(#prompt - PROMPT_LINES)
      end
      lines[#lines + 1] = ""
    end
    vim.list_extend(lines, vim.split(vim.trim(r.text), "\n", { plain = true }))
    lines[#lines + 1] = ""
    sections[#sections + 1] = { first = first, last = #lines, reply = r }
  end
  return lines, sections
end

---The section holding line `lnum`, if any.
---@param sections relay.ReplySection[]
---@param lnum integer
---@return relay.ReplySection?
function M.section_at(sections, lnum)
  for _, s in ipairs(sections) do
    if lnum >= s.first and lnum <= s.last then
      return s
    end
  end
  return nil
end

return M
