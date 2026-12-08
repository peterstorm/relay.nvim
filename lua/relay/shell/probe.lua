-- Takes a Probe: one snapshot of tmux panes, Pi registrations and terminal buffers.
-- Every read is best-effort; a missing source is an empty one, never an error.

local discover = require("relay.core.discover")
local snapshot = require("relay.shell.snapshot")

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

---@param tmux string[]
---@return string?
local function tmux_panes(tmux)
  if vim.fn.executable(tmux[1]) ~= 1 then
    return nil
  end
  local cmd = vim.list_extend(vim.list_extend({}, tmux), { "list-panes", "-a", "-F", discover.TMUX_FORMAT })
  local ok, done = pcall(function()
    return vim.system(cmd, { text = true }):wait(2000)
  end)
  if not ok or done.code ~= 0 then
    return nil
  end
  return done.stdout
end

---@return { decoded: any, alive: boolean }[]
local function registrations()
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

---Process names in a job's tree (breadth-first, bounded), and the cwd of the first process
---named in `wanted` — read from /proc where the OS has one.
---@param pid integer
---@param wanted table<string, true>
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
        if wanted[info.name] and cwd == nil then
          cwd = vim.uv.fs_readlink(("/proc/%d/cwd"):format(p))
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
  local wanted = {}
  for _, c in ipairs(claude_commands) do
    wanted[c] = true
  end
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "terminal" then
      local chan, pid = vim.bo[buf].channel, vim.b[buf].terminal_job_pid
      if chan and chan > 0 and pid then
        local names, cwd = process_tree(pid, wanted)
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
    tmux = tmux_panes(config.tmux),
    registrations = registrations(),
    terminals = terminals(config.claude_commands),
    claude_commands = config.claude_commands,
  }
end

return M
