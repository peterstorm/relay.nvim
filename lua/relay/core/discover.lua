-- Discovery: a Probe (a snapshot of tmux, Pi registrations and terminal buffers) becomes the
-- live Targets, ranked by how well they match Neovim's cwd. Resolution decides between the
-- tab's pinned target, the single match, a picker, or nothing. All pure.

---@alias relay.Target
---| { transport: "tmux", agent: "claude", pane: string, window: string, cwd: string, label: string }
---| { transport: "nvim-term", agent: "claude", bufnr: integer, chan: integer, cwd: string?, label: string }
---| { transport: "pi-socket", agent: "pi", socket: string, pid: integer, cwd: string, pane: string?, label: string }

---@class relay.TerminalProbe
---@field bufnr integer
---@field chan integer
---@field cwd string? cwd of the agent process, when the OS reports it
---@field commands string[] process names in the job's tree

---What asking tmux for its panes gave.
---@alias relay.TmuxSource
---| { kind: "panes", raw: string } raw `list-panes -a -F TMUX_FORMAT` output
---| { kind: "absent" } no tmux, or no tmux server: nothing to find, nothing wrong
---| { kind: "failed", reason: string } tmux is there but could not be read

---@class relay.Probe
---@field cwd string Neovim's cwd
---@field home string
---@field own_pane string? $TMUX_PANE of Neovim
---@field tmux relay.TmuxSource
---@field registrations { decoded: any, alive: boolean }[]
---@field terminals relay.TerminalProbe[]
---@field claude_commands string[]

---Every live target, split by whether it matches Neovim's cwd; each part best first.
---@class relay.Ranking
---@field matching relay.Target[]
---@field others relay.Target[]
---@field hint string? why discovery may have missed sessions

---@alias relay.Resolution
---| { kind: "use", target: relay.Target }
---| { kind: "pick", options: relay.Target[] }
---| { kind: "none", hint: string? }

local M = {}

M.TMUX_FORMAT = "#{pane_id}\t#{window_id}\t#{pane_current_command}\t#{pane_current_path}\t#{session_name}:#{window_index}.#{pane_index}"

---@param t relay.Target
---@return string
function M.key(t)
  if t.transport == "tmux" then
    return "tmux:" .. t.pane
  elseif t.transport == "nvim-term" then
    return "term:" .. t.bufnr
  elseif t.transport == "pi-socket" then
    return "pi:" .. t.socket
  end
  error("unreachable transport: " .. tostring(t.transport))
end

---@alias relay.TargetKey
---| { kind: "pi", socket: string }
---| { kind: "tmux", pane: string }
---| { kind: "term", bufnr: integer }

---What a key from M.key names, or nil for anything M.key never makes. The one reader of the
---key grammar: reply matching and the reply context go through it.
---@param key string?
---@return relay.TargetKey?
function M.parse_key(key)
  if type(key) ~= "string" then
    return nil
  end
  local kind, rest = key:match("^(%a+):(.+)$")
  if kind == "pi" then
    return { kind = "pi", socket = rest }
  elseif kind == "tmux" then
    return { kind = "tmux", pane = rest }
  elseif kind == "term" and rest:match("^%d+$") then
    return { kind = "term", bufnr = tonumber(rest) }
  end
  return nil
end

---@param path string
---@param home string
---@return string
local function tilde(path, home)
  if path == home then
    return "~"
  elseif path:sub(1, #home + 1) == home .. "/" then
    return "~" .. path:sub(#home + 1)
  end
  return path
end

---@class relay.PaneRow
---@field pane string
---@field window string
---@field command string
---@field cwd string
---@field address string

---@param raw string
---@return relay.PaneRow[]
function M.parse_tmux(raw)
  local rows = {}
  for line in raw:gmatch("[^\n]+") do
    local pane, window, command, cwd, address = line:match("^(%%%d+)\t(@%d+)\t([^\t]*)\t(/[^\t]*)\t([^\t]+)$")
    if pane then
      rows[#rows + 1] = { pane = pane, window = window, command = command, cwd = cwd, address = address }
    end
  end
  return rows
end

local function is_abs(s)
  return type(s) == "string" and s:sub(1, 1) == "/"
end

---A Pi registration file, parsed; nil when it is not one.
---@param decoded any
---@param home string
---@return relay.Target?
function M.parse_registration(decoded, home)
  if type(decoded) ~= "table" or decoded.v ~= 1 or decoded.agent ~= "pi" then
    return nil
  end
  local pid = decoded.pid
  if type(pid) ~= "number" or pid < 1 or pid ~= math.floor(pid) then
    return nil
  end
  if not (is_abs(decoded.cwd) and is_abs(decoded.socket)) then
    return nil
  end
  local pane = type(decoded.tmuxPane) == "string" and decoded.tmuxPane:match("^%%%d+$") and decoded.tmuxPane or nil
  local name = type(decoded.label) == "string" and decoded.label ~= "" and decoded.label or nil
  return {
    transport = "pi-socket",
    agent = "pi",
    socket = decoded.socket,
    pid = pid,
    cwd = decoded.cwd,
    pane = pane,
    label = table.concat(vim.tbl_filter(function(s)
      return s ~= nil
    end, { "pi", name, pane, tilde(decoded.cwd, home) }), " · "),
  }
end

---@param list string[]
---@return table<string, true>
local function set_of(list)
  local s = {}
  for _, v in ipairs(list) do
    s[v] = true
  end
  return s
end

---@param probe relay.Probe
---@return relay.PaneRow[]
local function pane_rows(probe)
  return probe.tmux.kind == "panes" and M.parse_tmux(probe.tmux.raw) or {}
end

---@param probe relay.Probe
---@param rows relay.PaneRow[]
---@return relay.Target[]
local function targets_from(probe, rows)
  local claude = set_of(probe.claude_commands)
  local out = {}
  for _, row in ipairs(rows) do
    if claude[row.command] then
      out[#out + 1] = {
        transport = "tmux",
        agent = "claude",
        pane = row.pane,
        window = row.window,
        cwd = row.cwd,
        label = ("claude · %s · %s"):format(row.address, tilde(row.cwd, probe.home)),
      }
    end
  end
  for _, term in ipairs(probe.terminals) do
    local is_claude = vim.iter(term.commands):any(function(c)
      return claude[c] ~= nil
    end)
    if is_claude then
      out[#out + 1] = {
        transport = "nvim-term",
        agent = "claude",
        bufnr = term.bufnr,
        chan = term.chan,
        cwd = term.cwd,
        label = ("claude · nvim terminal %d%s"):format(term.bufnr, term.cwd and (" · " .. tilde(term.cwd, probe.home)) or ""),
      }
    end
  end
  for _, reg in ipairs(probe.registrations) do
    local target = reg.alive and M.parse_registration(reg.decoded, probe.home) or nil
    if target then
      out[#out + 1] = target
    end
  end
  return out
end

---Every live target the probe saw, in a stable order.
---@param probe relay.Probe
---@return relay.Target[]
function M.targets(probe)
  return targets_from(probe, pane_rows(probe))
end

---0 when the target sits in Neovim's cwd, 1 when in an ancestor of it, nil when unrelated.
---$HOME and / never count as ancestors (they would match everything), only as an exact cwd.
---A target with no known cwd (a terminal of this Neovim, where the OS would not say) ranks 1.
---@param target_cwd string?
---@param cwd string
---@param home string
---@return integer?
function M.cwd_rank(target_cwd, cwd, home)
  if target_cwd == nil then
    return 1
  elseif target_cwd == cwd then
    return 0
  elseif target_cwd == home or target_cwd == "/" then
    return nil
  elseif cwd:sub(1, #target_cwd + 1) == target_cwd .. "/" then
    return 1
  end
  return nil
end

---@param target relay.Target
---@param window string? Neovim's own tmux window
---@param windows table<string, string> pane id → window id
---@return boolean
local function shares_window(target, window, windows)
  if window == nil then
    return false
  end
  if target.transport == "tmux" then
    return target.window == window
  elseif target.transport == "pi-socket" then
    return target.pane ~= nil and windows[target.pane] == window
  end
  return target.transport == "nvim-term" -- inside this very Neovim
end

---Targets ranked for the probe: exact cwd before ancestor, the same tmux window breaking
---ties, then discovery order.
---@param probe relay.Probe
---@return relay.Ranking
function M.rank(probe)
  local rows = pane_rows(probe)
  local windows = {}
  for _, row in ipairs(rows) do
    windows[row.pane] = row.window
  end
  local window = probe.own_pane and windows[probe.own_pane] or nil
  local scored = {}
  for i, target in ipairs(targets_from(probe, rows)) do
    local cwd_rank = M.cwd_rank(target.cwd, probe.cwd, probe.home)
    scored[#scored + 1] = {
      target = target,
      matches = cwd_rank ~= nil,
      score = (cwd_rank or 2) * 2 + (shares_window(target, window, windows) and 0 or 1),
      order = i,
    }
  end
  table.sort(scored, function(a, b)
    if a.score ~= b.score then
      return a.score < b.score
    end
    return a.order < b.order
  end)
  local ranking = { matching = {}, others = {}, hint = nil }
  for _, s in ipairs(scored) do
    local part = s.matches and ranking.matching or ranking.others
    part[#part + 1] = s.target
  end
  if probe.tmux.kind == "failed" then
    ranking.hint = "tmux: " .. probe.tmux.reason
  end
  return ranking
end

---Every target in the ranking, matching ones first.
---@param ranking relay.Ranking
---@return relay.Target[]
function M.all(ranking)
  return vim.list_extend(vim.list_extend({}, ranking.matching), ranking.others)
end

---@param pinned string? the tab's pinned target key
---@param ranking relay.Ranking
---@return relay.Resolution
function M.resolve(pinned, ranking)
  if pinned then
    for _, t in ipairs(M.all(ranking)) do
      if M.key(t) == pinned then
        return { kind = "use", target = t }
      end
    end
  end
  local matching = ranking.matching
  if #matching == 1 then
    return { kind = "use", target = matching[1] }
  elseif #matching > 1 then
    return { kind = "pick", options = vim.list_extend({}, matching) }
  end
  return { kind = "none", hint = ranking.hint }
end

return M
