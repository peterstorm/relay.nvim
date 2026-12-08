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

---@class relay.Probe
---@field cwd string Neovim's cwd
---@field home string
---@field own_pane string? $TMUX_PANE of Neovim
---@field tmux string? raw `list-panes -a -F TMUX_FORMAT` output; nil when tmux is unavailable
---@field registrations { decoded: any, alive: boolean }[]
---@field terminals relay.TerminalProbe[]
---@field claude_commands string[]

---@alias relay.Resolution
---| { kind: "use", target: relay.Target }
---| { kind: "pick", options: relay.Target[] }
---| { kind: "none" }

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

---Every live target the probe saw, in a stable order.
---@param probe relay.Probe
---@return relay.Target[]
function M.targets(probe)
  local claude = set_of(probe.claude_commands)
  local out = {}
  for _, row in ipairs(probe.tmux and M.parse_tmux(probe.tmux) or {}) do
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

---0 when the target sits in Neovim's cwd, 1 when in an ancestor of it (never $HOME or /,
---which would match everything), nil when unrelated.
---@param target_cwd string?
---@param cwd string
---@param home string
---@return integer?
function M.cwd_rank(target_cwd, cwd, home)
  if target_cwd == nil then
    return 1 -- a terminal inside this Neovim whose cwd the OS would not say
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

---Targets ranked for the probe: matching ones first (exact cwd, then ancestor; same tmux
---window breaks ties), then the rest. `matched` is the count of matching targets at the front.
---@param probe relay.Probe
---@return relay.Target[] ranked, integer matched
function M.rank(probe)
  local windows = {}
  for _, row in ipairs(probe.tmux and M.parse_tmux(probe.tmux) or {}) do
    windows[row.pane] = row.window
  end
  local window = probe.own_pane and windows[probe.own_pane] or nil
  local scored = {}
  for i, target in ipairs(M.targets(probe)) do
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
  local ranked, matched = {}, 0
  for _, s in ipairs(scored) do
    ranked[#ranked + 1] = s.target
    if s.matches then
      matched = matched + 1
    end
  end
  return ranked, matched
end

---@param pinned string? the tab's pinned target key
---@param ranked relay.Target[]
---@param matched integer
---@return relay.Resolution
function M.resolve(pinned, ranked, matched)
  if pinned then
    for _, t in ipairs(ranked) do
      if M.key(t) == pinned then
        return { kind = "use", target = t }
      end
    end
  end
  if matched == 1 then
    return { kind = "use", target = ranked[1] }
  elseif matched > 1 then
    return { kind = "pick", options = vim.list_slice(ranked, 1, matched) }
  end
  return { kind = "none" }
end

return M
