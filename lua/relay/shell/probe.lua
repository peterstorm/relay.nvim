-- Takes a Probe: one snapshot of tmux panes, Pi registrations and terminal buffers.
-- A missing source is an empty one, never an error. A tmux that is present but unreadable
-- is reported in the probe, so "no session found" can say why.

local discover = require("relay.core.discover")
local snapshot = require("relay.shell.snapshot")
local tmux_adapter = require("relay.shell.tmux")

local M = {}

---The registry directory the Pi extension writes to (same rule on both sides).
---@return string
function M.registry_dir()
  local runtime = vim.env.XDG_RUNTIME_DIR
  if runtime and runtime ~= "" then
    return runtime .. "/relay"
  end
  local tmp = (vim.env.TMPDIR and vim.env.TMPDIR ~= "") and vim.env.TMPDIR:gsub("/+$", "") or "/tmp"
  return ("%s/relay-%d"):format(tmp, vim.uv.getuid())
end

local TMUX_WAIT_MS = 2000

---@param tmux string[]
---@return relay.TmuxSource
function M.tmux_panes(tmux)
  if vim.fn.executable(tmux[1]) ~= 1 then
    return { kind = "absent" }
  end
  local cmd = vim.list_extend(vim.list_extend({}, tmux), { "list-panes", "-a", "-F", discover.TMUX_FORMAT })
  local ok, done = pcall(function()
    return vim.system(cmd, { text = true }):wait(TMUX_WAIT_MS)
  end)
  if not ok then
    return { kind = "failed", reason = tostring(done) }
  elseif done.code == 0 then
    return { kind = "panes", raw = done.stdout or "" }
  elseif tmux_adapter.says_missing(done.stderr) then
    return { kind = "absent" } -- no server: no panes, and nothing wrong
  elseif done.signal ~= 0 then
    return { kind = "failed", reason = ("list-panes gave no answer within %d ms"):format(TMUX_WAIT_MS) }
  end
  local why = vim.trim(done.stderr or "")
  return { kind = "failed", reason = why ~= "" and why or ("list-panes exit " .. done.code) }
end

---Registration files in the registry, each with whether its process is alive. A file that
---is not JSON is skipped: a registration being written, or something else entirely.
---@return { decoded: any, alive: boolean }[]
function M.registrations()
  local out = {}
  for _, file in ipairs(vim.fn.glob(M.registry_dir() .. "/pi-*.json", false, true)) do
    local fh = io.open(file, "r")
    if fh then
      local raw = fh:read("*a")
      fh:close()
      local ok, decoded = pcall(vim.json.decode, raw)
      if ok then
        local pid = type(decoded) == "table" and decoded.pid or nil
        out[#out + 1] = { decoded = decoded, alive = type(pid) == "number" and vim.uv.kill(pid, 0) == 0 }
      end
    end
  end
  return out
end

local LSOF_WAIT_MS = 1000

---A process's working directory: /proc on Linux, lsof where there is no /proc (macOS).
---nil when neither can tell, which ranking treats as "unknown", not "elsewhere".
---@param pid integer
---@return string?
function M.process_cwd(pid)
  local from_proc = vim.uv.fs_readlink(("/proc/%d/cwd"):format(pid))
  if from_proc then
    return from_proc
  elseif vim.fn.executable("lsof") ~= 1 then
    return nil
  end
  -- -a: AND the filters; -d cwd: only the cwd descriptor; -Fn: one "n<path>" field per line.
  local ok, done = pcall(function()
    return vim.system({ "lsof", "-a", "-p", tostring(pid), "-d", "cwd", "-Fn" }, { text = true }):wait(LSOF_WAIT_MS)
  end)
  if not ok or done.code ~= 0 then
    return nil
  end
  for line in (done.stdout or ""):gmatch("[^\n]+") do
    if line:sub(1, 2) == "n/" then
      return line:sub(2)
    end
  end
  return nil
end

---Every pid in a process's tree, itself included (breadth-first, five levels).
---@param pid integer
---@return table<integer, true>
function M.tree_pids(pid)
  local set, queue = {}, { pid }
  for _ = 1, 5 do
    local next_level = {}
    for _, p in ipairs(queue) do
      set[p] = true
      local ok, children = pcall(vim.api.nvim_get_proc_children, p)
      if ok then
        vim.list_extend(next_level, children)
      end
    end
    if #next_level == 0 then
      break
    end
    queue = next_level
  end
  return set
end

---Process names in a job's tree (breadth-first, bounded), and the cwd of the first process
---named in `wanted`.
---@param pid integer
---@param wanted string[]
---@return string[] names, string? cwd
local function process_tree(pid, wanted)
  local names, cwd = {}, nil
  local queue, depth = { pid }, 0
  while #queue > 0 and depth < 5 do
    local next_level = {}
    for _, p in ipairs(queue) do
      local ok, info = pcall(vim.api.nvim_get_proc, p)
      if ok and info then
        names[#names + 1] = info.name
        if cwd == nil and vim.list_contains(wanted, info.name) then
          cwd = M.process_cwd(p)
        end
      end
      local cok, children = pcall(vim.api.nvim_get_proc_children, p)
      if cok then
        vim.list_extend(next_level, children)
      end
    end
    queue, depth = next_level, depth + 1
  end
  return names, cwd
end

---@param claude_commands string[]
---@return relay.TerminalProbe[]
local function terminals(claude_commands)
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "terminal" then
      local chan, pid = vim.bo[buf].channel, vim.b[buf].terminal_job_pid
      if chan and chan > 0 and pid then
        local names, cwd = process_tree(pid, claude_commands)
        out[#out + 1] = { bufnr = buf, chan = chan, cwd = cwd, commands = names }
      end
    end
  end
  return out
end

---@param config { tmux: string[], claude_commands: string[] }
---@return relay.Probe
function M.take(config)
  return {
    cwd = snapshot.real(vim.fn.getcwd()),
    home = snapshot.real(vim.env.HOME or "/"),
    own_pane = vim.env.TMUX_PANE,
    tmux = M.tmux_panes(config.tmux),
    registrations = M.registrations(),
    terminals = terminals(config.claude_commands),
    claude_commands = config.claude_commands,
  }
end

return M
